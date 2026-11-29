#!/bin/bash
# Shared dispatch library for claude-pilot skills (dev-pilot, dev-groom, etc.)
#
# Single entrypoint: dispatch_claude_pilot (no args — entry command derived from $SKILL)
# Reads JSON from process-inherited stdin (fd 0).
# Sets up worktree, scrubs env, installs EXIT trap, runs claude-pilot,
# and delivers the result via mika callback.
#
# Callers MUST NOT set their own EXIT or TERM trap (they would be overwritten
# silently — bash trap is process-scoped, not function-scoped).
#
# Cancel discriminator protocol (mika#749):
#   Reason file: /tmp/mika-cancel-reason-{PID}
#   Writer (cancel-time): cancel_task_and_kill pre-writes STATUS=CANCELLED_BY_OPERATOR
#   Writer (signal-time): TERM trap self-writes STATUS=CANCELLED_BY_SIGNAL (if absent)
#   Reader (exit-time): EXIT trap reads the file and prefixes the callback envelope
#   Consumer: self-dev-callback recognizes STATUS=CANCELLED_BY_* and skips retry
#
# Per-skill tool ownership (mika#1173 restored after the prompt-only design
# regressed 5 times since #934): each dispatch skill registers its OWN tool —
# dev-pilot owns `run_claude_pilot` (skill enum: ["dev-pilot"], entry /mika),
# dev-groom owns `run_claude_pilot_groom` (skill enum: ["dev-groom"], entry
# /mika-groom-ticket). Both handlers source this lib and call
# dispatch_claude_pilot; the case switch on $SKILL routes to the right entry
# command. The skill field stays required on both tools for engine
# dispatch-class derivation (executor.rs derive_dispatch_class).

# --- Internal helpers (underscore-prefixed, not part of the API contract) ---

# mika#TBD (containment Phase 2a): fs-cut sandbox for the pilot subprocess.
# Prepends bwrap to the claude-pilot invocation so the process runs with a
# minimal-visibility filesystem AND a clean environment AND fresh kernel
# namespaces (pid/ipc/uts/cgroup/user). Combined with the caller's env
# scrub (see executor.rs `sandboxed_pilot_env`), the pilot cannot see or
# exfiltrate operator-home secrets, cross-repo worktrees, other host
# processes' env vars, or host IPC channels.
#
# Design (Phase 2a, fs-only — Phase 2b adds `--unshare-net` + egress relay):
#
#   Kernel isolation:
#     * `--as-pid-1`           make the pilot PID 1 in the namespace (removes
#                              the bwrap reaper whose /proc/1/environ would
#                              leak the mika-spirit host env with API keys)
#     * `--unshare-user/pid/ipc/uts/cgroup` — no cross-process channel back
#                              to host, /proc shows only sandbox processes
#     * `--new-session --die-with-parent` — no controlling tty, sandbox dies
#                              with parent
#     * `--clearenv` + `--setenv ...` — env allowlist for NON-SECRET vars
#                              only (no ANTHROPIC_API_KEY / AWS_* / NPM_TOKEN
#                              inheritance)
#     * `--perms 0600 --ro-bind-data <fd> ...` — secret channel (mika#2039).
#                              A `--setenv` value lands in bwrap's argv, which
#                              /proc/<pid>/cmdline exposes to every local user;
#                              secrets are handed over on a file descriptor
#                              instead and re-exported by the entrypoint
#                              prologue. Enforced by
#                              scripts/verify-no-secret-in-setenv.sh and
#                              tests/test_sandbox_no_secret_in_argv.sh.
#
#   Filesystem allowlist (no `--ro-bind / /` — that would expose /var, /srv,
#                        cross-worktree /data/workspace paths):
#     * ro binds : /usr, /bin, /sbin, /lib, /lib64, /etc, /opt
#                   (toolchain, ca-certs, resolver config, rust runtime)
#     * tmpfs   : /home, /tmp, /var/tmp, /run
#                   (blanks operator-home + host tempdirs)
#     * ro binds under /home (must come AFTER `--tmpfs /home`) :
#                 ~/.local (uv + claude-pilot binary), ~/.claude (plugin cache),
#                 ~/.nvm (node runtime), ~/.cargo/{registry,config.toml,bin}
#                 (crate cache + config — NOT credentials.toml)
#     * rw binds: $WORKTREE_DIR (branch worktree), ~/.mika/data (transcripts),
#                 $_PILOT_LOG_DIR (session log, mika#2165 — see the audit below)
#     * git binds (mika#2141), derived by path from the worktree's own
#       gitdir + commondir — never /data/workspace in bulk:
#         rw  $PARENT_GIT/worktrees/<this worktree>   HEAD, index, per-worktree refs
#         rw  $PARENT_GIT/objects                     commit writes objects here
#         rw  $PARENT_GIT/refs/heads/<dirname>        see the granularity note
#         rw  $PARENT_GIT/logs/refs/heads/<dirname>   its reflog
#         rw  $PARENT_GIT/refs/remotes/origin         fetch updates tracking refs
#         rw  $PARENT_GIT/refs/tags                   fetch auto-follows new tags
#         ro  $PARENT_GIT/refs                        read every ref, delete none
#         ro  $PARENT_GIT/config                      resolve the remote
#         ro  $PARENT_GIT/packed-refs, info/          316 packed refs; info/exclude
#         ro  the generated pilot gitconfig           identity + https rewrite
#
#   NOT bound (per coherence threat-model review):
#     * ~/.ssh, ~/.aws, ~/.config, ~/.mika (except /data), /var/spool/*
#     * ~/.cargo/credentials.toml (cargo publish secret — dev-pilot never
#                                  publishes; safe to omit)
#     * ~/.config/gh (contains hosts.yml with gh token) — the gh CLI does NOT
#                     get a token inside the sandbox at all (mika#2056): its
#                     api.github.com calls are MITM'd by the egress proxy, which
#                     injects the credential host-side. The sandbox holds no
#                     GitHub token in env or on disk.
#     * $SSH_AUTH_SOCK, docker.sock, dbus, cm/NATS unix sockets
#     * /data/workspace outside the branch worktree and the narrow git
#       paths listed above (other worktrees, other repositories)
#     * $PARENT_GIT/hooks — the sandbox runs no repository hooks; CI is the
#                           gate, and the rescue path already used --no-verify
#
#   EVERY ABSOLUTE PATH THE PILOT WRITES, AND WHETHER IT IS BOUND (mika#2165
#   AC5). This table is the reason the list above can be trusted: twice now a
#   writer reached a path the bind set did not cover, and both times the write
#   succeeded into the sandbox tmpfs and vanished with the container — no
#   error, no warning. Add a writer, add a row, or the third one is already
#   written and merely not yet noticed.
#
#     writer                                     target                                    status
#     ----------------------------------------   ---------------------------------------   ------
#     claude-pilot logger.py:27-28               $_PILOT_LOG_DIR/<task-id>.log             BOUND (mika#2165)
#     ANTHROPIC_LOG_FILE (mika#1705)             ~/.mika/data/pilot-transcripts/<id>.jsonl BOUND
#     git (index, refs, objects)                 $PARENT_GIT/... (see the block above)     BOUND (mika#2141)
#     heartbeat.py / inbox_writer.py /           HTTP urlopen                              no filesystem
#       permission_events.py
#     notify.py                                  subprocess.Popen                          no filesystem
#     egress proxy (dispatch-lib, host `nohup`)  /var/log/mika/pilot-egress-proxy.log      HOST-side; the
#                                                                                          in-sandbox instance
#                                                                                          redirects >&2 into
#                                                                                          the .stderr
#
#   The remaining /tmp/ and /var/log occurrences in the pilot's tier1.py and
#   permissions.py are classification PATTERNS, not writes. Audited 2026-09-06:
#   there is no third hole.
#
#   Read this next paragraph before narrowing or widening anything above.
#
#   Until mika#2141 this section read "NOT bound: /data/workspace outside the
#   branch worktree" with no git exception, and that line was load-bearing in
#   the worst way: a linked worktree's `.git` is a FILE holding an absolute
#   path into the parent repository, so binding only $WORKTREE_DIR left the
#   sandbox with no gitdir at all. Every git command returned `fatal: not a
#   git repository`, and for the month from 2026-08-04 no pilot could commit.
#   The stated doctrine made the breakage read as a decision. Whoever edits
#   this list next: change the binds and this text in the same commit.
#
#   What the git binds do NOT close, stated so it is arbitrated rather than
#   discovered. None of these is what AC2 closes — file access to other
#   worktrees and other repositories, which stays closed and is proven closed on
#   every run by skills/bundled/_shared/tests/test_sandbox_git_usable.sh.
#
#     * The object store is shared, so `git show <other branch>:<file>` succeeds
#       from inside. Inherent to sharing objects; a full clone grants the same.
#
#     * The branch-ref bind is a DIRECTORY, not a single ref file. It grants
#       write and delete on every branch sharing this branch's <type>/<issue>/
#       prefix. Binding the single file was MEASURED and does not work: git
#       creates `<ref>.lock` as a sibling and renames it, so a file bind yields
#       `cannot lock ref 'HEAD': Read-only file system` and no commit at all.
#       That is also why the slashless-branch guard below cannot be swapped for
#       a narrower bind — `dirname` collapsing to `refs/heads` is a real
#       widening with no narrower alternative, so it aborts instead.
#
#     * `refs/remotes/origin` is writable in full. An in-sandbox process can
#       set `refs/remotes/origin/main` to any commit, and the host-side rebase
#       gate reads exactly those refs to decide `behind=`. A poisoned tracking
#       ref makes the host skip a rebase it should have run. Accepted: the
#       pilot already holds the branch it is about to push, and CI on the PR is
#       the gate a stale base cannot pass silently.
#
#     * The repository's own `config` is bound read-only, and git reads
#       repo-local config at HIGHER precedence than the staged global one. See
#       the note above _PILOT_GITCONFIG_HOST.
#
#     * The PARENT CHECKOUT's directory PATH exists inside the sandbox, because
#       bwrap materialises the intermediate directories of every bind. Measured,
#       so that "visible" is not confused with "readable": it holds `.git` and
#       nothing else — no Cargo.toml, no crates/, no working tree — and that
#       `.git` shows exactly the entries bound above. Sibling worktrees are NOT
#       listed under it, other repositories in /data/workspace are absent, and
#       the meta-repo's own files are absent. A containment probe here must
#       assert content unreachability, not path non-existence; asserting the
#       latter reports a leak that is not one.
#
# NOT included in Phase 2a: network cut (`--unshare-net` + egress relay).
# Phase 2b tracks that separately — until it lands, an in-sandbox process
# still has full outbound network access (can exfil via HTTP, DNS, SNI).
# The invariant "Exec-si-contenu" holds only after Phase 2a + 2b ship.
#
# Opt-out: `MIKA_PILOT_SANDBOX=0` (or `false`/`no`/`off`/`disabled`,
# case-insensitive) reverts to direct invocation. Default: enabled. Also
# degrades gracefully to direct invocation if `bwrap` is not on PATH
# (WARN-logged) — first-rollout deployment tolerance.
_pilot_sandbox_enabled() {
    local mode="${MIKA_PILOT_SANDBOX:-1}"
    case "$(echo "$mode" | tr '[:upper:]' '[:lower:]')" in
        0|false|no|off|disabled) return 1 ;;
        *) return 0 ;;
    esac
}

# mika#2165: THE single point of truth for the pilot's session-log directory.
#
# Three parties name this directory and they must name the SAME one:
#
#   1. the pilot, from INSIDE the sandbox — claude-pilot cli.py:216-219 opens
#      "<log-dir>/<task-id>.log";
#   2. the bwrap bind below (_pilot_log_bind_args) — what makes that write
#      land on the host instead of the sandbox's ephemeral tmpfs root;
#   3. the host, AFTER the session — the .stderr sibling, the post-flight
#      guard, dev-groom's /ce:plan gate, and the callback reporters.
#
# INVARIANT: the path passed to --log-dir == the path bound == the path read
# post-flight. Touch one, touch all three in the same commit — the same
# discipline the gitdir block above states for mika#2141.
#
# Until mika#2165 there were three spellings: a hardcoded literal, a
# ${PILOT_LOG_DIR:-...} that only the READERS honoured, and a bare `--log-dir`
# that fell through to claude-pilot's own Python `const`. So PILOT_LOG_DIR
# moved the readers without moving the writer, and nothing bound anything —
# every .log since 2026-08-04 was written into the sandbox tmpfs and lost with
# the container, silently.
#
# A FUNCTION, not a variable assigned at source time. That distinction is not
# style: PILOT_LOG_DIR is an environment override, and an override read once at
# load answers with the default for every caller that sets it AFTER sourcing —
# silently, which is the exact failure class this ticket exists to close. It
# was measured: the first cut of this fix froze the value here, and three
# probes in test-dispatch-lib.sh that set PILOT_LOG_DIR after the source went
# on reading /var/log/claude-pilot. Resolving late keeps the override honoured
# wherever it is set.
#
# It ASSIGNS $_PILOT_LOG_DIR; it does not print it. That is not a style
# preference either — it is the mika#2039 secret-channel guard, and the second
# cut of this fix was measured red against it.
#
# The whole dispatch runs under `set -x` with BASH_XTRACEFD, and _emit_callback
# tails that trace back to the caller. `_scrub_secrets_from_output` only
# rewrites `NAME=value` and known token shapes, so an accessor that printed
# would be read as `$(_pilot_log_dir)` and land `++ printf %s <value>` in the
# trace — a line shape no scrubber here covers. The value at stake today is a
# directory path, not a credential; but the guard is deliberately shape-based,
# because a guard that reasoned per-value is the one that lets the next writer
# through. Assigning emits `+ _PILOT_LOG_DIR=<value>`, which is the shape the
# scrubber was built for.
#
# The other two ways out were rejected: relaxing the guard would trade a
# structural property for a convenience, and wrapping the printf in
# `set +x`/restore (the _stage_pilot_gh_token bracket) would hide the line
# rather than stop producing it — and would teach the next contributor that
# tripping the guard is answered by silencing the trace.
#
# COST, named: an assigning accessor can go stale. Every reader must call
# `_pilot_log_dir` immediately before reading `$_PILOT_LOG_DIR`, on the same
# line, so the pair cannot drift apart under a later edit. That co-location is
# not left to discipline — test-dispatch-lib.sh refuses any read of
# $_PILOT_LOG_DIR that is not on a line which also calls the resolver.
_pilot_log_dir() {
    _PILOT_LOG_DIR="${PILOT_LOG_DIR:-/var/log/claude-pilot}"
}

# ---------------------------------------------------------------------------
# mika#2496 — le plafond de tours du pilote, armé à la source
# ---------------------------------------------------------------------------
#
# claude-pilot expose un plafond de tours SDK-NATIF depuis toujours : le drapeau
# `--max-turns` (cli.py:69), validé >= 1 (cli.py:85-87), mappé sur
# `GuardrailConfig.maxTurns` (cli.py:157-158) et remis au SDK en clair
# (agent.py:1194-1195), qui termine alors le run sur un `ResultMessage`
# authentique de sous-type `error_max_turns`. Ce fichier ne le passait à AUCUN
# de ses trois sites de lancement, donc chaque dispatch tournait sous le défaut
# amont `maxTurns=200` (types.py:77).
#
# C'est ce qui explique les deux emballements de référence : #2484 à 201 tours
# est `maxTurns=200` qui A MORDU (le mécanisme marche de bout en bout, il est
# réglé à 200 parce que rien en aval ne l'a jamais réglé), et #2425 à 142 tours
# est simplement passé dessous. La règle « kill à 120 tours » était donc
# applicable en vol depuis le début — et mieux que par un compteur lu de
# l'extérieur, qui ne pourrait tuer que par signal au groupe de processus et
# perdrait au passage le JSON de sortie, le `Turns:`/`Cost:` du callback et
# toute la chaîne de récupération post-vol.
#
# LE FREIN EN DOLLARS, LUI, N'EXISTE PAS EN AMONT. `--max-budget` est parsé,
# validé, résolu, porté jusqu'à `_sdk_guardrail_kwargs` — et la branche
# `if config.maxBudgetUsd > 0:` s'y termine sur un `pass` (agent.py:1198-1201).
# Le sous-type `error_max_budget_usd` est déclaré et classé en aval : un
# vocabulaire de terminaison pour un mécanisme que rien ne peut produire. Le
# commentaire qui l'autorise — « application-level guardrails still apply » —
# est faux sur cet axe précis : `stallThreshold`, `emptyResponseThreshold`,
# `idleTimeoutMs`, `toolWaitCeilingMs` et `modelWaitCeilingMs` mesurent tous du
# TEMPS ou de la PRODUCTIVITÉ, aucun ne mesure des dollars. Aucun site ici ne
# passe donc `--max-budget` : il serait accepté, validé, porté et ignoré, et le
# poser ferait paraître le budget fermé dans l'argv, dans la ligne
# `pilot_budget_armed` ci-dessous et dans la lecture de quiconque ouvrirait ce
# fichier. Une borne annoncée et inerte est pire que pas de borne — elle éteint
# la question. Suivi : `senara-solutions/claude-pilot`.
#
# UNE FONCTION, pas une variable assignée au chargement, et elle ASSIGNE au
# lieu d'imprimer : les deux contraintes sont celles de `_pilot_log_dir`
# ci-dessus et elles valent ici pour les mêmes raisons (une surcharge lue une
# seule fois répond le défaut à tout appelant qui la pose après le `source` ; un
# accesseur imprimant se lirait `$(_pilot_max_turns)` et poserait `++ printf`
# dans la trace `set -x`, forme qu'aucun scrubber ne couvre — garde mika#2039).
# Le coût est le même aussi : tout lecteur de `$_PILOT_MAX_TURNS` doit appeler
# `_pilot_max_turns` sur la MÊME ligne, et test-dispatch-lib.sh refuse toute
# lecture non co-localisée.
#
# LE DÉFAUT A ÉTÉ LIVRÉ DÉSARMÉ PAR mika#2496, ET EST ARMÉ À 150 PAR mika#2542.
# Le plan de mika#2496 faisait de la distribution mesurée des tours des runs
# ABOUTIS une vérification bloquante (V2) préalable à l'armement, précisément
# parce qu'armer à 120 tronquerait #2425 (142 tours) : livrer une borne qui
# coupe la population saine déplace le défaut au lieu de le fermer. Le plafond
# 150 a donc d'abord vécu dans `~/.mika/.env` (`source=env`) ; mika#2542 le
# rapporte ici une fois V2 fournie (voir sa note plus bas).
#
# Le `0` n'est pas une valeur invalide mais LE ROLLBACK :
#
#   ""  ou "0"  -> le drapeau n'est PAS passé ; claude-pilot retombe sur son
#                  propre `maxTurns=200`, soit le comportement d'avant
#                  mika#2496 à l'octet près
#   entier > 0  -> ce plafond, `source=env` (sauf label de ticket, mika#2542)
#   non défini  -> le défaut ci-dessous
#   autre       -> le défaut, PLUS une ligne `pilot_budget_invalid` nommant la
#                  valeur fautive entre guillemets. Un désarmement par coquille
#                  sur un frein de coût serait la panne silencieuse que tout
#                  ceci ferme.
#
# `_PILOT_MAX_TURNS` porte « la borne, ou rien » : vide quand désarmé, les
# chiffres sinon. C'est ce qui rend `${_PILOT_MAX_TURNS:+--max-turns …}` juste
# aux sites de lancement — le drapeau littéral y reste visible (le scan de
# source l'exige) tout en disparaissant de l'argv quand la borne est absente.
#
# mika#2542 — LE PLAFOND SE RÉSOUT AUSSI DEPUIS LE LABEL DU TICKET. Trois
# implements `loop-substrate` consécutifs (#2532, #2536, #2519) ont été coupés à
# 151 tours sous le plafond 150 : cette classe touche la famille de handlers,
# le Rust, les tests et la doc, et elle est intrinsèquement plus longue que le
# trafic nominal. Le défaut in-file est ARMÉ à 150 dans le même geste — V2 de
# mika#2496 est rapportée par ce ticket : 150 tourne en production depuis le
# 2026-09-24 et ses seuls dépassements mesurés sont la classe qu'on exempte.
# Livrer l'exception sans la règle qu'elle exempte (règle qui ne vivait alors
# que dans `~/.mika/.env`) aurait été la forme la plus fragile du travail.
#
# La cascade, et SON ORDRE EST LE LIVRABLE :
#
#   1. PILOT_MAX_TURNS défini et ("" ou "0") -> ROLLBACK, pas de drapeau  (env)
#   2. un label de PILOT_LABEL_TURN_CEILINGS -> ce plafond             (label)
#   3. PILOT_MAX_TURNS entier > 0            -> cette valeur             (env)
#   4. sinon                                 -> le défaut in-file    (default)
#
# Le palier 1 est AU-DESSUS du label : un label qui écraserait le rollback
# ferait cesser le rollback d'être un rollback, pendant un incident, sans que
# rien ne le dise. Le palier 2 est AU-DESSUS du palier 3 : l'hôte de production
# porte `PILOT_MAX_TURNS=150`, donc un label placé sous l'env serait inerte
# partout où il compte — mergé, déployé, zéro effet, aucune ligne rouge (classe
# mika#2205). Coût nommé : `PILOT_MAX_TURNS=50` ne borne PAS un ticket
# `loop-substrate` sous 200 ; les gestes qui le font sont retirer le label, ou
# `PILOT_MAX_TURNS=0`.
#
# L'argument `$1` est la liste CSV des labels du ticket (`LABELS`, posée par
# `_set_up_worktree`). Elle est PASSÉE, jamais lue par portée dynamique — même
# raison que `_pilot_log_dir` : un état posé 500 lignes plus haut par une autre
# fonction peut être lu périmé sans que rien ne le dise. Un site qui oublierait
# l'argument résout « aucun label », donc le défaut : l'oubli est fail-safe
# vers 150, jamais vers 200, et test-dispatch-lib.sh le refuse quand même.
#
# L'invalidité est posée INDÉPENDAMMENT de la résolution : `PILOT_MAX_TURNS=abc`
# sur un ticket `loop-substrate` résout 200 par le label ET émet
# `pilot_budget_invalid` — la coquille est dite même quand elle ne décide rien.

# mika#2542 — la table label → plafond de tours. UN SEUL SITE : aucun autre
# lecteur de label ne décide d'un plafond (AC5).
#
# Format de fil `label=plafond`, une entrée par ligne : c'est la forme que
# `scripts/check-pilot-turn-ceiling-labels.sh` extrait SANS exécuter ce fichier
# pour vérifier que chaque clé est déclarée dans `.github/labels.yml`. Un label
# non déclaré y est SUPPRIMÉ au prochain sync (`delete-other-labels: true`),
# sans événement `unlabeled` : le relèvement deviendrait inerte en silence. Une
# réécriture qui changerait cette forme rendrait la garde aveugle — son exit 3
# et son harnais négatif sont là pour que ça se voie.
#
# `200` est une valeur POSÉE, pas mesurée : les trois runs de référence ont été
# COUPÉS à 151, on ignore combien de tours ils auraient pris. Si la classe
# recoupe à 201, c'est la valeur qu'il faut revoir, pas le mécanisme — et
# `source=label` sur la ligne `pilot_budget_armed` est ce qui distingue notre
# 200 du `maxTurns=200` amont de claude-pilot.
PILOT_LABEL_TURN_CEILINGS=(
    "loop-substrate=200"
)

# Assigne `_PILOT_LABEL_CEILING` / `_PILOT_LABEL_CEILING_NAME` depuis le CSV `$1`
# et rend 0 quand un label de la table a décidé, 1 sinon. ASSIGNE, n'imprime
# pas (mika#2039, même contrainte que `_pilot_max_turns`). Appariement EXACT sur
# un élément du CSV : on encadre (`,$1,`) et on cherche `,<label>,`. Un glob de
# sous-chaîne à la manière de `_label_to_type` apparierait `not-loop-substrate`
# ou `loop-substrate-v2` — tolérable pour un préfixe de commit, faux pour un
# frein de coût. La première entrée de la table qui apparie décide.
_pilot_label_turn_ceiling() {
    local _csv=",${1:-},"
    local _entry _label
    _PILOT_LABEL_CEILING=""
    _PILOT_LABEL_CEILING_NAME=""
    for _entry in "${PILOT_LABEL_TURN_CEILINGS[@]}"; do
        _label="${_entry%%=*}"
        case "$_csv" in
            *",${_label},"*)
                _PILOT_LABEL_CEILING="${_entry#*=}"
                _PILOT_LABEL_CEILING_NAME="$_label"
                return 0
                ;;
        esac
    done
    return 1
}

_pilot_max_turns() {
    # LE défaut de flotte, un seul site. Armé à 150 par mika#2542 (V2 de
    # mika#2496 rapportée). Vide = désarmé.
    local _default="150"

    _PILOT_MAX_TURNS_SOURCE="default"
    _PILOT_MAX_TURNS_INVALID=""
    _PILOT_MAX_TURNS_LABEL=""

    # L'invalidité est dite quel que soit le palier qui décide.
    if [ -n "${PILOT_MAX_TURNS:-}" ] && [ "$PILOT_MAX_TURNS" != "0" ] \
        && ! grep -qE -- '^[1-9][0-9]*$' <<<"$PILOT_MAX_TURNS"; then
        _PILOT_MAX_TURNS_INVALID="$PILOT_MAX_TURNS"
    fi

    if [ -n "${PILOT_MAX_TURNS+set}" ] \
        && { [ -z "$PILOT_MAX_TURNS" ] || [ "$PILOT_MAX_TURNS" = "0" ]; }; then
        # Palier 1 — le ROLLBACK, explicite : le drapeau ne sera pas passé, et
        # aucun label n'a voix au chapitre.
        _PILOT_MAX_TURNS=""
        _PILOT_MAX_TURNS_SOURCE="env"
    elif _pilot_label_turn_ceiling "${1:-}"; then
        # Palier 2 — le label du ticket. Au-dessus de l'env : voir la cascade.
        _PILOT_MAX_TURNS="$_PILOT_LABEL_CEILING"
        _PILOT_MAX_TURNS_SOURCE="label"
        _PILOT_MAX_TURNS_LABEL="$_PILOT_LABEL_CEILING_NAME"
    elif [ -n "${PILOT_MAX_TURNS:-}" ] && [ -z "$_PILOT_MAX_TURNS_INVALID" ]; then
        # Palier 3 — un entier positif dans l'env.
        _PILOT_MAX_TURNS="$PILOT_MAX_TURNS"
        _PILOT_MAX_TURNS_SOURCE="env"
    else
        # Palier 4 — non défini, ou illisible (et alors DIT ci-dessus).
        _PILOT_MAX_TURNS="$_default"
    fi

    # Le résolveur ne RELIT jamais `$_PILOT_MAX_TURNS` : chaque branche l'écrit
    # une fois et une seule. Une relecture ferait de lui son propre lecteur, et
    # la garde de co-location ne peut pas distinguer ce lecteur-là d'un site de
    # lancement qui aurait oublié d'appeler le résolveur.
    return 0
}

# mika#2496 (U2) — le budget en vigueur est DIT à chaque lancement.
#
# Doctrine mika#2293, citée parce qu'elle décrit ce ticket mot pour mot : *un
# réglage qu'on ne peut pas observer n'est pas un réglage, c'est un espoir.* Le
# `240/900` donné à mika-arch le 06/09 a échoué en silence jusqu'au 11/09 faute
# d'une ligne disant quel couple était réellement en vigueur.
#
# ELLE LIT L'ARGV, JAMAIS L'INTENTION DU RÉSOLVEUR. C'est la seule façon qu'elle
# ne puisse pas annoncer une borne qui n'a pas été passée — le défaut que
# mika#2304 nomme : « un champ qui affirme, avec autorité, l'override qui n'a
# pas eu lieu ». `source=` vient du résolveur parce que l'argv ne porte pas la
# provenance, et `source=unset` dit qu'aucun résolveur n'a tourné (co-location
# rompue) au lieu de rapporter une provenance inventée.
#
# `max_turns=none` est la lecture honnête d'un dispatch désarmé : aucun plafond
# n'est passé, claude-pilot tourne sous son `maxTurns=200`. Le nom de
# l'événement est conservé tel quel malgré cette valeur, parce que le contrôle
# positif publié dans CLAUDE.md compte les dispatches qui ont RÉSOLU un budget —
# et que zéro `error_max_turns` avec zéro `pilot_budget_armed` ne dit rien du
# tout, quand zéro avec un compte d'armements non nul dit que la flotte ne
# s'emballe pas (classe mika#2205).
#
# `cost_bound=absent_upstream` est posé EN DUR et c'est le point : cette ligne
# refuse d'annoncer un budget dollars, parce qu'il n'en existe aucun (voir le
# `pass` de `_sdk_guardrail_kwargs` ci-dessus). Elle nomme l'absence au lieu de
# la taire ; le jour où le suivi cpp aboutit, c'est cette valeur qui change.
#
# SINK : appelée depuis `_run_pilot_sandboxed`, donc sous la redirection
# `2>"$STDERR_FILE"` du site de lancement, donc — pour le dispatch nominal —
# dans `$PILOT_LOG_DIR/<task-id>.stderr` après `_scrub_secrets_from_output`.
# C'est le sillon forensique per-dispatch que le Signal S lit déjà. L'émettre
# avant la ligne de lancement l'enverrait sur le stderr propre de dispatch-lib,
# que l'exécuteur ne lit QUE sur `if !status.success()` : sur un dispatch qui
# réussit, le tuyau est jeté sans être lu et la ligne n'atterrit dans aucun
# fichier — c'est très exactement le Signal M, mesuré par mika#2050. Limite
# héritée et non refermée ici : les deux pilotes de revise redirigent vers un
# `mktemp` qu'ils suppriment quelques lignes plus bas, donc leur ligne n'est
# persistée nulle part (Signal S, § « Limit — the revise path captures nothing »).
#
# À l'ancrage : lire `^dispatch-lib: `, jamais le jeton nu. Ce `.stderr` porte
# aussi la prose du pilote, et mika#2050 a mesuré le faux positif — une session
# discutant du signal se lisait comme une émission.
_emit_pilot_budget_line() {
    local _mt="none" _prev="" _arg
    for _arg in "$@"; do
        if [ "$_prev" = "--max-turns" ]; then
            _mt="$_arg"
            break
        fi
        _prev="$_arg"
    done

    if [ -n "${_PILOT_MAX_TURNS_INVALID:-}" ]; then
        echo "dispatch-lib: pilot_budget_invalid PILOT_MAX_TURNS=\"${_PILOT_MAX_TURNS_INVALID}\" — valeur ignorée, le plafond vient d'un autre palier (voir source= ci-dessous)" >&2
    fi

    # mika#2542 — `label=` n'est émis QUE quand un label a décidé : un champ
    # vide se lirait comme un label nommé « vide ». Placé après `source=` et
    # avant `cost_bound=`, qui reste en dernier ; tout grep existant sur
    # `max_turns=` ou `source=` continue d'apparier.
    local _lbl=""
    if [ "${_PILOT_MAX_TURNS_SOURCE:-}" = "label" ] && [ -n "${_PILOT_MAX_TURNS_LABEL:-}" ]; then
        _lbl=" label=${_PILOT_MAX_TURNS_LABEL}"
    fi

    echo "dispatch-lib: pilot_budget_armed max_turns=${_mt} source=${_PILOT_MAX_TURNS_SOURCE:-unset}${_lbl} cost_bound=absent_upstream" >&2

    # mika#2636 (L1.f, L1.g) — PORTE 3 : la taille estimée du plan servi, et le
    # seuil en vigueur. MESURE, jamais refus.
    #
    # LE SINK N'EST PAS NÉGOCIABLE, et c'est la leçon la plus coûteuse de ce
    # ticket. Cette ligne est posée ICI — à côté de `pilot_budget_armed`, donc
    # sous la redirection `2>"$STDERR_FILE"` du site de lancement — pour la
    # raison que le bloc ci-dessus vient d'écrire : l'émettre avant le
    # lancement l'enverrait sur le stderr propre de dispatch-lib, que
    # l'exécuteur ne lit QUE sur `if !status.success()`. Un dispatch implement
    # RÉUSSIT, donc le tuyau serait jeté sans être lu et la ligne n'atterrirait
    # dans AUCUN fichier (Signal M, mesuré par mika#2050).
    #
    # La co-location achète en plus la corrélation que Prime demande SANS
    # JOINTURE : « ce dispatch avait 150 tours pour 1 400 lignes » se lit dans
    # un seul fichier, deux lignes consécutives.
    #
    # Le seuil est DIT à chaque lancement, y compris quand aucun plan n'est
    # servi : doctrine mika#2293, *un réglage qu'on ne peut pas observer n'est
    # pas un réglage, c'est un espoir*. D'autant plus nécessaire ici que la
    # borne R4 rend cette valeur gouvernante d'UNE SEULE moitié — elle décide ce
    # que le groomeur VISE, jamais ce que l'architecte REFUSE.
    # La co-location ne porte que sur `$_PLAN_SIZE_MAX_LOC` lui-même ; les deux
    # champs de diagnostic (`_INVALID`, `_SOURCE`) sont hors de son prédicat,
    # donc le résolveur est appelé ici sur sa propre ligne, lisiblement.
    _plan_size_max_loc
    if [ -n "${_PLAN_SIZE_MAX_LOC_INVALID:-}" ]; then
        echo "dispatch-lib: plan_size_threshold_invalid PLAN_SIZE_MAX_LOC=\"${_PLAN_SIZE_MAX_LOC_INVALID}\" — valeur ignorée, le seuil retombe sur le défaut in-file (voir source= ci-dessous)" >&2
    fi
    _plan_size_max_loc; echo "dispatch-lib: plan_size_threshold_resolved threshold_loc=${_PLAN_SIZE_MAX_LOC} source=${_PLAN_SIZE_MAX_LOC_SOURCE:-unset}" >&2

    # Émise SEULEMENT quand un plan-on-branch a été détecté (donc
    # `SKILL = dev-pilot`), jamais sur les pilotes de revise, pour qui la
    # question n'a pas de sens. Et TOUJOURS quand il l'a été, y compris
    # `total_loc=absent` : sans cela, zéro ligne se lirait « tous les plans sont
    # dimensionnés » alors qu'elle voudrait dire « aucun ne l'est » — classe
    # mika#2205 appliquée à la sonde de ce ticket. `absent` et jamais `0` : *un
    # `null` n'est jamais un `0`* (mika#2331).
    if [ -n "${_PLAN_SIZE_PLAN_PATH:-}" ]; then
        local _ps_total="${_PLAN_SIZE_TOTAL:-absent}" _ps_verdict="unknown"

        # mika#2701 (L1) — LA SECONDE MOITIÉ DE PORTE 3 : la même ligne porte
        # aussi la borne PAR VOL de mika#2693 et le plafond dont elle dérive.
        # Elle MESURE, elle ne refuse rien — la file groomée entière le lui
        # doit : un plan déjà groomé ne repasse par aucune porte de groom au
        # dispatch suivant, donc refuser ici gèlerait d'un coup tout
        # `docs/plans/`.
        #
        # D1 — LE PLAFOND VIENT DE `$_mt`, c'est-à-dire de l'ARGV QUI PART, et
        # de rien d'autre. Pas des labels : mika#2542 AC5 donne UN SEUL lecteur
        # à la table des plafonds. Pas de l'état amont résolu non plus — il est
        # posé par une autre fonction et se lit périmé sans que rien ne le dise
        # (scan de co-location mika#2496), et le résoudre ici ferait de cette
        # fonction un SECOND décideur de plafond. L'argv est le seul terme qui
        # ne peut pas mentir sur ce que le vol avait : il mesure le fait, là où
        # un plafond relu ailleurs mesurerait l'intention.
        #
        # D2 — `ceiling=` porte le plafond RÉSOLU, donc 150 sur budget désarmé
        # et jamais `none` : sans lui, le `per_flight_bound_loc=243` qui
        # l'accompagne serait un nombre sans dérivation possible. Rien n'est
        # perdu — la valeur brute d'argv est sur la ligne immédiatement
        # au-dessus (`pilot_budget_armed max_turns=none`), et `ceiling_source=`
        # est le lien explicite entre les deux.
        #
        # D3 — `under_bound`/`over_bound`, jamais le vocabulaire du verdict par
        # PR : deux unités, deux vocabulaires. Les réutiliser ferait qu'un
        # `grep over_threshold` sur le corpus de logs apparierait
        # indifféremment une borne en lignes-par-PR et une borne en
        # lignes-dérivées-de-tours — le défaut que le titre même de la
        # solution-doc de ce gate nomme.
        #
        # D4 — `per_flight_note=` n'est émis que NON VIDE, comme `label=`
        # ci-dessus : un champ vide se lirait comme une note nommée « vide ».
        local _pf_ceiling="" _pf_verdict="unknown" _pf_note=""
        case "$_mt" in
            none)
                # Option absente de l'argv = budget DÉSARMÉ. Le résolveur fait
                # le repli sur 150, et il le DIT dans `ceiling_source=`.
                : ;;
            ''|*[!0-9]*)
                # Population mesurée aujourd'hui : VIDE — `_pilot_max_turns`
                # n'assigne jamais que `""` ou des chiffres. Le garde-fou
                # existe pour la raison opératoire : le résolveur de borne fait
                # de l'ARITHMÉTIQUE sur son argument, et l'argv est sa seule
                # entrée qui ne vienne pas d'un résolveur de la maison. Même
                # dessin que les deux lignes `*_invalid` ci-dessus.
                echo "dispatch-lib: plan_size_flight_ceiling_invalid max_turns=\"${_mt}\" — plafond d'argv illisible, la borne par vol retombe sur le repli (voir ceiling_source= ci-dessous)" >&2 ;;
            *)
                _pf_ceiling="$_mt" ;;
        esac

        case "$_ps_total" in
            ''|*[!0-9]*)
                # `absent` et `unparsable` rendent tous deux `unknown` : aucun
                # total comparable. Les deux VALEURS restent distinctes sur la
                # ligne, parce que leurs remèdes sont opposés — groomer le plan,
                # ou réparer le motif.
                #
                # LES DEUX VERDICTS PARTAGENT CETTE BRANCHE, et c'est délibéré :
                # un `per_flight_verdict` chiffré sur un total illisible serait
                # un `0` déguisé en mesure (*un `null` n'est jamais un `0`*,
                # mika#2331).
                : ;;
            *)
                if _plan_size_max_loc; [ "$_ps_total" -gt "$_PLAN_SIZE_MAX_LOC" ]; then
                    _ps_verdict="over_threshold"
                else
                    _ps_verdict="under_threshold"
                fi
                if _plan_size_per_flight_bound "$_pf_ceiling"; [ "$_ps_total" -gt "$_PLAN_SIZE_PER_FLIGHT_BOUND" ]; then
                    _pf_verdict="over_bound"
                else
                    _pf_verdict="under_bound"
                fi
                ;;
        esac

        # Le résolveur est rappelé sur CHACUNE des lignes qui lisent sa famille
        # de globales, et ce n'est pas une redondance : c'est la contrainte V3
        # de mika#2693, qui refuse toute lecture de `$_PLAN_SIZE_PER_FLIGHT_*`
        # non co-localisée avec son résolveur. L'idiome est exactement celui que
        # les lignes voisines emploient déjà pour `_plan_size_max_loc`, et le
        # résolveur est pur pour un argument donné.
        _plan_size_per_flight_bound "$_pf_ceiling"; _pf_note="${_PLAN_SIZE_PER_FLIGHT_NOTE:+ per_flight_note=${_PLAN_SIZE_PER_FLIGHT_NOTE}}"
        # `plan=` RESTE EN DERNIER, et les quatre champs s'insèrent avant lui :
        # il porte un chemin, donc la seule valeur de la ligne qui pourrait un
        # jour contenir un espace — un champ terminal reste parsable, un champ
        # au milieu ne l'est plus. C'est aussi le précédent de mika#2542, qui a
        # inséré `label=` avant `cost_bound=` pour que tout grep existant
        # continue d'apparier.
        _plan_size_max_loc; _plan_size_per_flight_bound "$_pf_ceiling"; echo "dispatch-lib: plan_size_estimate total_loc=${_ps_total} threshold_loc=${_PLAN_SIZE_MAX_LOC} verdict=${_ps_verdict} per_flight_bound_loc=${_PLAN_SIZE_PER_FLIGHT_BOUND} ceiling=${_PLAN_SIZE_PER_FLIGHT_CEILING} ceiling_source=${_PLAN_SIZE_PER_FLIGHT_CEILING_SOURCE} per_flight_verdict=${_pf_verdict}${_pf_note} plan=${_PLAN_SIZE_PLAN_PATH}" >&2
    fi
}

# ---------------------------------------------------------------------------
# mika#2636 — l'estimation de taille est une section obligatoire du plan
# ---------------------------------------------------------------------------
#
# Le défaut, mesuré n=2 sur compteur corrigé (cpp#259) : deux implements
# consécutifs ont été coupés au plafond de tours sur le seul critère du VOLUME —
# mika#2161 (pilote `73720a14`, 151 tours, ≈ 1 470 lignes hors `docs/`) et
# mika#2633 (pilote `2bd6fca0`, 151 tours, ≈ 1 170 lignes) — et AUCUN de leurs
# plans ne portait d'estimation de taille. À l'inverse, le plan de mika#1960
# phase 2 en portait une (≈ 515 estimées, 716 mesurées) et n'est pas mort de
# volume. La pratique « découper en phases au groom » existait depuis le
# 2026-10-01 et RIEN ne la vérifiait : la seconde passe architecte a validé le
# plan de mika#2161 en `PLAN_GROOMED` sans que quoi que ce soit demande la
# taille.
#
# TROIS PORTES, UNE SEULE REFUSE — et c'est la répartition canonique de la
# maison, détection permissive / décision stricte :
#
#   porte 1, le PROMPT du groomeur   `_PLAN_SIZE_RULE`          intention
#   porte 2, l'ARCHITECTE            Plan-Size Gate (L2/L3)     REFUS
#     + rattrapage structurel ici si le revise n'a pas ajouté la section
#   porte 3, le DISPATCH implement   `plan_size_estimate`       MESURE
#
# Ce que le `grep` peut juger : la section est-elle PRÉSENTE, le total est-il
# PARSABLE. Ce qu'il ne peut PAS : le total est-il CRÉDIBLE, le découpage en
# phases est-il RÉEL. Ces deux-là appartiennent à l'architecte, et c'est pour
# ça que la porte 2 est la seule qui refuse — avec les verdicts qui existent
# déjà (ITERATE / ESCALATE), donc sans aucun mode d'échec neuf dans la boucle.
#
# PORTE 3 NE REFUSE JAMAIS, et la file groomée entière le lui doit. Les deux
# plans morts étaient groomés AVANT ce correctif ; un plan déjà groomé sur
# disque, dont le corps de ticket porte les trois signaux du gate, ne repasse
# par AUCUNE porte de groom au dispatch suivant (`_detect_plan_on_branch` lit le
# callout, bascule `ENTRY_COMMAND` et le pilote part). Refuser un dispatch dont
# le plan ne porte pas la section gèlerait d'un coup la totalité des plans
# existants de `docs/plans/`. L'absence est NOMMÉE (`total_loc=absent`), pas
# refusée.

# Le seuil, trois paliers maison. Nom NU (sans préfixe `MIKA_`), par le
# précédent tenu dans ce fichier : `PILOT_LOG_DIR` et `PILOT_MAX_TURNS` le sont,
# et `sandboxed_pilot_env` (`env_clear()` + allowlist positive) n'admet pas plus
# un `PILOT_*` nu qu'un `MIKA_*` — le nom nu est une convention sur le relais
# `inject_pilot_dispatch_env`, jamais un contournement de scrub (mika#2508).
#
# ET C'EST L'INSCRIPTION DANS CE RELAIS QUI LE FAIT TRAVERSER, pas la forme du
# nom. `PLAN_SIZE_MAX_LOC` est déclaré dans `PILOT_DISPATCH_ENV`
# (`crates/mika-agent/src/skills/executor.rs`) aux côtés de ses deux voisins ;
# sans cette ligne, le palier `source=env` serait inerte dans tout child de
# dispatch — le résolveur retomberait toujours sur le défaut in-file — et les
# deux prompts architecte annonceraient un réglage que rien ne peut changer.
#
# ASSIGNE, n'imprime pas, et pour les deux raisons de `_pilot_max_turns` : une
# surcharge lue une seule fois au chargement répondrait le défaut à tout
# appelant qui la pose après le `source`, et un accesseur imprimant se lirait
# `$(_plan_size_max_loc)` et poserait `++ printf %s <valeur>` dans la trace
# `set -x`, forme qu'aucun scrubber ne couvre (garde mika#2039). Le coût est le
# même aussi : tout lecteur de `$_PLAN_SIZE_MAX_LOC` doit appeler
# `_plan_size_max_loc` sur la MÊME ligne, et test-dispatch-lib.sh (S11) refuse
# toute lecture non co-localisée.
#
#   absent ou vide        -> le défaut in-file                      (default)
#   entier > 0            -> cette valeur                               (env)
#   illisible, 0, négatif -> le défaut, PLUS `plan_size_threshold_invalid`
#                            nommant la valeur entre guillemets
#
# LE `0` NE DÉSARME PAS. Sur une garde dont le rôle est de borner un coût, une
# coquille ne doit pas être un désarmement silencieux — c'est l'inverse de la
# lecture de `PILOT_MAX_TURNS`, où le `0` EST le rollback, et l'asymétrie est
# délibérée : là le `0` rend la main à un plafond amont qui existe, ici il
# n'existe rien en dessous.
_plan_size_max_loc() {
    # LE défaut, un seul site. Posé par mika#2636 sur n=2, PAS mesuré sur une
    # distribution : il est à réviser sur la première distribution que la ligne
    # `plan_size_estimate` produira (V4).
    local _default="1000"

    _PLAN_SIZE_MAX_LOC_SOURCE="default"
    _PLAN_SIZE_MAX_LOC_INVALID=""

    # L'invalidité est posée INDÉPENDAMMENT de la résolution : la coquille est
    # dite même quand elle ne décide rien.
    if [ -n "${PLAN_SIZE_MAX_LOC:-}" ] \
        && ! grep -qE -- '^[1-9][0-9]*$' <<<"$PLAN_SIZE_MAX_LOC"; then
        _PLAN_SIZE_MAX_LOC_INVALID="$PLAN_SIZE_MAX_LOC"
    fi

    if [ -n "${PLAN_SIZE_MAX_LOC:-}" ] && [ -z "$_PLAN_SIZE_MAX_LOC_INVALID" ]; then
        _PLAN_SIZE_MAX_LOC="$PLAN_SIZE_MAX_LOC"
        _PLAN_SIZE_MAX_LOC_SOURCE="env"
    else
        _PLAN_SIZE_MAX_LOC="$_default"
    fi

    # Le résolveur ne RELIT jamais `$_PLAN_SIZE_MAX_LOC` : chaque branche
    # l'écrit une fois et une seule. Une relecture ferait de lui son propre
    # lecteur, et la garde de co-location ne peut pas distinguer ce lecteur-là
    # d'un appelant qui aurait oublié le résolveur.
    return 0
}

# mika#2693 — LA SECONDE BORNE DU MÊME GATE, ET ELLE EST EN TOURS.
#
# Voisinage délibéré : les deux bornes du Plan-Size Gate se lisent ensemble.
# Celle du dessus est PAR PR, en lignes, et la même pour tous les tickets ;
# celle-ci est PAR VOL, dérivée du plafond de tours DU ticket (150 par défaut,
# 200 avec `loop-substrate`). Elles ne se remplacent pas — la première protège
# la revue, la seconde protège le vol — et LA PLUS SERRÉE MORD.
#
# LA DÉRIVATION, et elle seule, vit ici :
#
#   tours_de_travail = plafond − orientation − fin_de_pipeline
#   borne_estimée    = tours_de_travail × débit / facteur
#
# Sa JUSTIFICATION vit dans `docs/solutions/dev-loop/`
# `une-estimation-de-taille-se-compare-a-un-seuil-dans-sa-propre-unite.md` :
# les trois vols morts au plafond le 2026-10-14 (mika#2683, #2654, #2687), la
# provenance de chacun des quatre paramètres ci-dessous, et la méthode pour les
# recalibrer sur une distribution. Un `.sh` n'a jamais eu besoin de la porter ;
# ce qu'il doit porter, c'est de quoi RECALCULER — un nombre nu ne serait pas
# recalibrable, et c'est la raison d'être de ce bloc.
#
# ARITHMÉTIQUE ENTIÈRE, PAR MISE À L'ÉCHELLE DES CONSTANTES. `bash` n'a pas de
# flottants, donc 9 lignes/tour et un facteur de 3 se portent par deux entiers
# DONT LE NOM DIT L'ÉCHELLE : 900 lignes pour 100 tours, et un facteur en
# pourcentage. LES DEUX MISES À L'ÉCHELLE S'ANNULENT (×1/100 puis ÷1/100), et
# c'est ce qui rend le calcul exact en UNE SEULE division :
#
#   borne = (plafond − 27 − 30) × 900 / 300
#
#   plafond 200 -> 143 × 900 / 300 = 429
#   plafond 150 ->  93 × 900 / 300 = 279
#
# QUI RECALIBRE LE DÉBIT À 9 LIGNES/TOUR ÉCRIT `900`, JAMAIS `9` — l'annulation
# est dite ici précisément pour que le prochain recalibrage ne divise pas la
# borne par cent en croyant la corriger.
#
# LES DEUX EXEMPLES TRAVAILLÉS CI-DESSUS SONT TENUS PAR LA SONDE X2 de
# `test-dispatch-lib.sh` (mika#2707) : écrits en prose, rien ne les reliait au
# résolveur, et un littéral de prose survit au recalibrage EN MENTANT — c'est la
# classe de défaut qu'X1 a fermée pour le plancher. Qui change une constante ici
# déplace les deux lignes du même geste, ou X2 tire.
#
# RECALIBRAGE DU 2026-10-16 (mika#2707), sur n = 7 vols post-mika#2695 ayant
# ouvert une PR : 35 -> 27 (max du corpus), 50 -> 30 (max des 6 hors aberrant),
# 750 -> 900 (sous le min des 6 hors reprise), 200 -> 300 (au-dessus de leur
# max). Trois paramètres serraient, un desserrait ; le composite vérifié vaut
# 6/7 avant comme après. Le relevé, sa méthode et son corpus vivent dans la
# solution-doc nommée ci-dessus.
_PLAN_SIZE_FLIGHT_ORIENTATION_TURNS=27
_PLAN_SIZE_FLIGHT_TAIL_TURNS=30
_PLAN_SIZE_FLIGHT_LOC_PER_100_TURNS=900
_PLAN_SIZE_FLIGHT_ESTIMATE_FACTOR_PCT=300

# `$1` = le plafond de tours DÉJÀ RÉSOLU (vide = budget désarmé).
#
# Quatre propriétés, chacune reprise d'un précédent tenu dans ce fichier :
#
#   1. IL ASSIGNE, IL N'IMPRIME PAS — même collision mika#2039 que
#      `_pilot_log_dir`, `_pilot_max_turns` et `_plan_size_max_loc` : un
#      accesseur imprimant se lirait `$(_plan_size_per_flight_bound)` et
#      poserait `++ printf %s <valeur>` dans la trace `set -x`, forme qu'aucun
#      scrubber ne couvre. Corollaire assumé et testé : tout lecteur de
#      `$_PLAN_SIZE_PER_FLIGHT_BOUND` appelle le résolveur sur la MÊME
#      invocation logique.
#   2. LE PLAFOND EST PASSÉ, jamais lu par portée dynamique — exactement la
#      contrainte que `_pilot_max_turns` s'impose pour `LABELS` : un état posé
#      500 lignes plus haut par une autre fonction peut être lu périmé sans que
#      rien ne le dise.
#   3. IL NE RELIT JAMAIS LA TABLE DES LABELS. mika#2542 AC5 est explicite :
#      `PILOT_LABEL_TURN_CEILINGS` a UN SEUL lecteur. Un second lecteur de
#      label serait la seconde table de classification de mika#2539 — juste le
#      jour où on l'écrit, divergente en silence ensuite.
#   4. PLAFOND VIDE ⇒ REPLI SUR 150, PROVENANCE DITE. `_PILOT_MAX_TURNS` est
#      vide dans un seul cas : le ROLLBACK (`PILOT_MAX_TURNS=0` ou `""`), où
#      claude-pilot retombe sur son `maxTurns=200` amont. On NE prend PAS 200 :
#      ce 200 appartient à un composant qu'on ne possède pas, et un rollback est
#      une posture d'incident. On prend 150, la valeur que CE fichier possède,
#      et qui est la direction prudente — borne plus serrée ⇒ plan plus petit ⇒
#      jamais une mort par volume. `disarmed_fallback` rend le choix visible au
#      lieu de le taire. Un site qui oublierait l'argument tombe sur le même
#      repli : l'oubli est fail-safe vers 150, jamais vers 200.
#
# PLANCHER : un plafond ≤ orientation + fin_de_pipeline (57 = 27 + 30) donne un
# nombre de tours de travail nul ou négatif. La borne est alors 0, JAMAIS un
# négatif — « un nombre plausible, présenté avec autorité, faux » est le défaut
# que l'ancre de `_PLAN_SIZE_TOTAL_RE` a déjà dû fermer — et la note porte
# `ceiling_below_pipeline_floor`, qui dit au groomeur que le plafond en vigueur
# ne peut héberger AUCUNE implémentation et qu'il faut le remonter à
# l'opérateur. Cas atteignable uniquement par un `PILOT_MAX_TURNS=50` délibéré.
# Ce plancher SUIT les deux constantes : il valait 85 avant le recalibrage du
# 2026-10-16, et le harnais le dérive (`$T2707_FLOOR`, mika#2707 / X1) plutôt
# que de le retaper — un littéral de test survit au recalibrage en mentant.
_plan_size_per_flight_bound() {
    # ASSIGNE : _PLAN_SIZE_PER_FLIGHT_BOUND
    #           _PLAN_SIZE_PER_FLIGHT_CEILING
    #           _PLAN_SIZE_PER_FLIGHT_CEILING_SOURCE  (resolved|disarmed_fallback)
    #           _PLAN_SIZE_PER_FLIGHT_NOTE            (""|ceiling_below_pipeline_floor)
    local _ceiling="${1:-}" _work

    _PLAN_SIZE_PER_FLIGHT_CEILING_SOURCE="resolved"
    _PLAN_SIZE_PER_FLIGHT_NOTE=""

    if [ -z "$_ceiling" ]; then
        _ceiling="150"
        _PLAN_SIZE_PER_FLIGHT_CEILING_SOURCE="disarmed_fallback"
    fi
    _PLAN_SIZE_PER_FLIGHT_CEILING="$_ceiling"

    _work=$(( _ceiling - _PLAN_SIZE_FLIGHT_ORIENTATION_TURNS - _PLAN_SIZE_FLIGHT_TAIL_TURNS ))
    if [ "$_work" -le 0 ]; then
        _PLAN_SIZE_PER_FLIGHT_BOUND=0
        _PLAN_SIZE_PER_FLIGHT_NOTE="ceiling_below_pipeline_floor"
        return 0
    fi

    _PLAN_SIZE_PER_FLIGHT_BOUND=$(( _work * _PLAN_SIZE_FLIGHT_LOC_PER_100_TURNS \
        / _PLAN_SIZE_FLIGHT_ESTIMATE_FACTOR_PCT ))
    return 0
}

# LES BLOCS CLÔTURÉS SONT RETIRÉS AVANT TOUTE LECTURE, et le plan de ce ticket
# en est la preuve vivante : son §3 documente le format dans un bloc
# ```markdown qui contient un titre `## Taille estimée` ET une ligne
# `Total estimé : 395 lignes` — l'exemple, pas la mesure. Un lecteur naïf qui
# prend le premier match rapporterait 395 pour un plan qui en annonce 530 : un
# nombre plausible, présenté avec autorité, FAUX. Pire, le terme 2 du
# rattrapage apparierait le titre cité et conclurait que la section est
# présente — un plan qui DOCUMENTE le format sans le remplir passerait la garde.
#
# Exactement le geste d'`auto_pull::is_groomed` pour ses trois prédicats de
# callout (mika#2120) : une ligne légitimement citée à l'intérieur d'un fence
# n'est pas une déclaration.
#
# FENCE NON TERMINÉ : rien n'est strippé, le corps entier est évalué. Le sens de
# l'arbitrage est celui de mika#2120 — un faux positif coûte une relance de
# revise, un faux négatif a coûté quinze heures de boucle.
# Les deux formes de clôture sont retirées (``` et ~~~). Un plan qui documente
# le format dans un bloc `~~~markdown` est exactement aussi « documenté sans
# être rempli » qu'avec des accents graves ; ne reconnaître qu'une des deux
# laisserait un trou sur une forme Markdown parfaitement valide.
_plan_size_strip_fences() {
    local _f="$1" _n
    _n=$(grep -cE '^[[:space:]]*(```|~~~)' "$_f" 2>/dev/null || true)
    if [ $(( _n % 2 )) -ne 0 ]; then
        cat "$_f"
        return 0
    fi
    awk '/^[[:space:]]*(```|~~~)/ { _inf = 1 - _inf; next } !_inf' "$_f"
}

# SITE UNIQUE de lecture de `$_PLAN_SIZE_HEADING_RE`, et **site unique de
# fenêtrage de la section**. Les trois consommateurs — le terme 2 du
# rattrapage, le re-test de journalisation et l'extraction du total — passent
# par ici, donc ils ne peuvent pas diverger sur le strip des fences, sur les
# drapeaux de `grep`, ni sur les bornes de la section.
#
# Rend sur stdout le CORPS DE LA SECTION, titre compris, ou RIEN. La borne de
# fin est le prochain titre de niveau 2 (`^## `), exclu.
#
# **AUCUN PIPE, et c'est un correctif mesuré, pas une préférence.** La première
# rédaction faisait `_plan_size_strip_fences "$_f" | grep -qiE …`. `grep -q`
# sort au PREMIER match et ferme le tuyau ; le producteur (`awk`/`cat`), qui
# écrit encore, prend SIGPIPE et sort en 141 ; sous `set -o pipefail` ce 141
# devient le statut du pipeline — donc la fonction rendait « section ABSENTE »
# pour un plan qui la porte. Mesuré : rc=141 et `total_loc=absent` sur un plan
# de 320 Ko portant `## 6. Taille estimée` et `Total estimé : 530 lignes`, et
# déterministe dès ~48 Ko de queue après le titre, c'est-à-dire sur le décile
# supérieur de la distribution que ce ticket existe pour mesurer.
#
# Les deux moitiés cassaient ensemble : le terme 2 du rattrapage tirait sur un
# plan CONFORME (relance de revise inutile, exactement la régression que
# mika#2544 a dû fermer), et la ligne de journal annonçait `absent` pour un plan
# dimensionné — donc les plus gros plans disparaissaient de la distribution qui
# doit recalibrer le seuil. `scripts/verify-no-sigpipe-grep.sh` garde cette
# forme et nomme ce fichier `pipefail: oui` ; son motif n'apparie que les
# producteurs `printf`/`echo`, donc un producteur en fonction est passé dessous.
# Le remède est celui que ce lint prescrit : une chaîne ici-document (`<<<`),
# qui n'a pas de pipeline et donc pas de SIGPIPE.
_plan_size_section_body() {
    local _f="$1" _body _hits _start
    [ -r "$_f" ] || return 0
    _body=$(_plan_size_strip_fences "$_f")
    # `|| true` : `grep` sort en 1 quand il ne trouve rien, et l'absence de
    # section est un résultat, pas une erreur.
    _hits=$(grep -niE -- "$_PLAN_SIZE_HEADING_RE" <<<"$_body" || true)
    [ -n "$_hits" ] || return 0
    # La sortie de `grep -n` commence par `<ligne>:` ; on prend le PREMIER match
    # par expansion de paramètre plutôt que par `| head -1`, qui serait un
    # second pipeline à SIGPIPE.
    _start=${_hits%%:*}
    awk -v s="$_start" '
        NR < s  { next }
        NR == s { print; next }
        /^##[[:space:]]/ { exit }
                { print }
    ' <<<"$_body"
}

_plan_size_section_present() {
    [ -n "$(_plan_size_section_body "$1")" ]
}

# Rend sur stdout EXACTEMENT un de trois jetons, et ils sont DISTINCTS :
#
#   absent      — aucune section `## Taille estimée` (ou plan illisible)
#   unparsable  — section présente, ligne `Total estimé :` non appariée
#   <n>         — le total
#
# Les confondre rendrait « le plan n'a pas été dimensionné » et « le plan a été
# dimensionné dans une forme que le lecteur ne sait pas lire » indiscernables,
# alors que les remèdes sont OPPOSÉS : groomer le plan, ou réparer le motif.
# Et aucun des deux n'est `0` : un total de zéro serait une valeur plausible,
# présentée avec autorité, fausse (*un `null` n'est jamais un `0`*, mika#2331).
#
# LE TOTAL EST CHERCHÉ DANS LA SECTION, jamais dans tout le document — et c'est
# une correction mesurée. La règle injectée au groomeur ORDONNE, au-dessus du
# seuil, de « découper en phases » et de « renvoyer explicitement la suite à un
# ticket de suivi ou à une phase nommée », et le gate architecte fait passer ce
# plan en jugeant « le périmètre de CETTE PR, jamais la somme des phases ». Un
# plan conforme à cette prescription porte donc légitimement un second
# `Total estimé :` plus loin, hors section — pour la suite différée. Lu sur tout
# le document, le dernier match gagnant, le lecteur rapportait ce total différé :
# mesuré, une section annonçant 850 et un § hors périmètre annonçant 1900
# rendaient `1900`, donc `verdict=over_threshold` sur un périmètre de 850. Le
# commentaire d'origine supposait que les totaux par phase PRÉCÈDENT le total
# global ; c'est faux de la population que la règle prescrit.
#
# DANS la section, le dernier match gagne toujours : un plan peut porter un
# sous-total par livrable avant son total, et le dernier est celui qui conclut.
#
# Borne NOMMÉE : l'appariement du total est sensible à la casse, là où celui du
# titre replie la casse. La forme prescrite est exacte sur cette ligne, et
# replier la casse ici n'achèterait rien de mesuré.
_plan_size_total_loc() {
    local _f="$1" _section _n
    [ -r "$_f" ] || { printf 'absent'; return 0; }
    _section=$(_plan_size_section_body "$_f")
    [ -n "$_section" ] || { printf 'absent'; return 0; }
    # Le motif est ancré sur la ligne ENTIÈRE, donc `s/…/\1/` remplace la ligne
    # par la capture : la sortie ne porte que le nombre, sans résidu de texte.
    # Chaîne ici-document et non pipeline : `tail -1` ne court-circuite pas,
    # mais la forme sans pipe est celle que le lint SIGPIPE prescrit et elle
    # retire la question.
    _n=$(sed -nE "s/${_PLAN_SIZE_TOTAL_RE}/\1/p" <<<"$_section" | tail -1)
    if [ -n "$_n" ]; then printf '%s' "$_n"; else printf 'unparsable'; fi
    return 0
}

# mika#2165: make that directory visible — and writable — from INSIDE.
#
# Narrow on purpose: this directory, never /var/log. /var/log/mika holds the
# egress-proxy log, an incident-diagnosis surface (mika#2041), and the pilot
# has no business writing there.
#
# The bind is rw, not --bind-try, and not a per-task subdirectory: the pilot
# creates its own file with open("a"), so it needs write on the DIRECTORY; and
# the host must re-read that file at the same path afterwards. A per-task
# subdirectory would add a fourth spelling to the invariant above and close
# nothing.
#
# The arg list is left EMPTY rather than binding unconditionally. A `--bind`
# whose source is missing makes bwrap fail outright: today's defect loses a
# log, a rigid bind would lose the session. The fallback is loud — that noise
# is the host half of AC3.
_pilot_log_bind_args() {
    local log_dir
    _pilot_log_dir; log_dir="$_PILOT_LOG_DIR"
    _PILOT_LOG_BIND_ARGS=()
    if [ ! -d "$log_dir" ] && ! mkdir -p "$log_dir" 2>/dev/null; then
        echo "dispatch-lib: pilot_log_guard.unmountable $log_dir does not exist and cannot be created — this session will leave no .log (mika#2165)" >&2
        return 0
    fi
    if [ ! -w "$log_dir" ]; then
        echo "dispatch-lib: pilot_log_guard.unwritable $log_dir is not writable — this session will leave no .log (mika#2165)" >&2
        return 0
    fi
    _PILOT_LOG_BIND_ARGS=(--bind "$log_dir" "$log_dir")
}

# Phase 2b (network cut): egress-proxy unix socket path + sandbox-side TCP
# bridge port. The proxy script is installed to ~/.local/bin by `make install`
# and speaks HTTP CONNECT with a hostname allowlist. See
# scripts/mika-pilot-egress-proxy for the allowlist + threat model.
_PILOT_EGRESS_SOCK="/tmp/mika-pilot-egress.sock"
_PILOT_EGRESS_TCP_PORT="8891"
_PILOT_EGRESS_PROXY_BIN="$HOME/.local/bin/mika-pilot-egress-proxy"

# The environment the host-side relay is launched with, and nothing else
# (`_ensure_pilot_egress_proxy` runs it under `env -i`). Each name is passed
# only when set in the caller. What the relay reads, and why each is here:
#   PATH               the relay's `#!/usr/bin/env python3` shebang
#   HOME               Path.home() -> ~/.claude/.credentials.json
#   LANG               interpreter locale
#   MIKA_EGRESS_DEBUG  the relay's own debug gate
#   SSL_CERT_FILE/DIR  read by OpenSSL for the upstream TLS context, when a
#   OPENSSL_CONF       host sets them (OpenSSL loads its config at init)
# Deliberately NOT here: `_MIKA_EGRESS_PREBIND_TEST_BARRIER` (a test seam the
# relay's tests set directly, never through this launcher) and `SSLKEYLOGFILE`
# (a diagnostic variable that would write upstream TLS secrets to disk).
# MIKA_PILOT_EGRESS_LOG_DIR is read by this shell for the redirection, not by
# the relay. A variable the relay comes to need for its function goes here.
_PILOT_EGRESS_RELAY_ENV_ALLOWLIST=(PATH HOME LANG MIKA_EGRESS_DEBUG SSL_CERT_FILE SSL_CERT_DIR OPENSSL_CONF)

# mika#2049: the relay-down stamp. Written HERE (shell), read by the engine
# (Rust) — the first file under `state/` to cross that boundary in this
# direction, so the convention is posed here rather than inherited.
#
# `$HOME/.mika` IS WRITTEN IN FULL, DELIBERATELY. Do NOT "harmonise" this on the
# `${MIKA_HOME:-$HOME/.mika}` pattern used by `MIKA_PR_ORIGIN_EPOCH_FILE` a few
# thousand lines below: `scrub_mika_env_vars` (crates/mika-agent/src/skills/
# executor.rs) strips EVERY `MIKA_*` variable from the dispatch child, `MIKA_HOME`
# included, so that `:-` has already fallen back by the time the line runs. It is
# code that looks like it handles the case and does not — and here the mistake is
# not cosmetic: the engine resolves the same path through `global_home_dir`, which
# DOES honour `MIKA_HOME`, so on an installation that sets it the two ends would
# name two different files. The stamp would be written in one place and looked for
# in another; gardes A and B, fail-open by construction, would read "no outage" and
# let every dispatch through — R5 false in production with a green test suite.
#
# Reader (sole): crates/mika-agent/src/pilot_egress_stamp.rs. The invariant is
# written at both ends and held by the source scan in test-dispatch-lib.sh.
_PILOT_EGRESS_DOWN_STAMP="$HOME/.mika/state/pilot-egress-down"

# Closed vocabulary of refusal motives, one per failure cause. Kept apart
# because the remedies differ — deploy the binary vs restart the relay — and the
# two populations must stay countable separately (precedent: `below_threshold`
# vs `no_ready_label_event`, mika#2131).
_PILOT_EGRESS_MOTIF_BINARY_MISSING="egress_binary_missing"
_PILOT_EGRESS_MOTIF_BIND_TIMEOUT="egress_bind_timeout"

# Helper daemon for anthropic api chain (2026-08-05).
# Addon path = installed alongside the proxy binary in ~/.local/bin/ (see
# Makefile install target); NOT a hardcoded repo path (would fail when
# dispatch-lib is extracted from mika-spirit binary in a fresh checkout).
_PILOT_HELPER_BIN="$HOME/.local/bin/mitmdump"
_PILOT_HELPER_PORT="8892"
_PILOT_HELPER_ADDON="$HOME/.local/bin/mika-pilot-anthropic-auth-addon.py"
# mika#2056: second mitmdump addon — injects the GitHub credential host-side on
# api.github.com / github.com so the sandbox never holds GH_TOKEN. Installed
# alongside the proxy + Anthropic addon by `make install`.
_PILOT_GH_HELPER_ADDON="$HOME/.local/bin/mika-pilot-github-auth-addon.py"
# mika#2056: host-only file the dispatcher rewrites with the current GitHub
# token before each spawn, for the github addon to read host-side. NEVER bound
# into the sandbox (not among the --ro-bind paths below). 0600.
#
# mika#2578: the declaration is CONDITIONAL, and the default is unchanged — a
# real dispatch still stages to "$HOME/.mika/pilot-gh-token". What the `:=`
# buys is that a HARNESS which exported the variable before sourcing this file
# keeps its own value. The one harness that needs it is
# `scripts/canary-pilot-containment`: it runs on the operator's real $HOME (it
# needs the relay, the ~/.mitmproxy CA and the installed proxy binary), exports
# a decoy GH_TOKEN, and calls _run_pilot_sandboxed five times — so before this,
# every canary run overwrote the host's live GitHub credential with the decoy
# and every in-flight pilot went 401 on api.github.com until the next dispatch
# restaged. The other five harnesses that source this file redirect $HOME to a
# temp tree instead, and are unaffected either way.
#
# The name is DELIBERATELY `_`-prefixed and is NOT an operator knob. Relaying it
# to the dispatch child would hand the service environment a lever over where a
# real dispatch writes its GitHub credential; it is therefore absent from
# SANDBOX_ENV_CORE_ALLOWLIST and from PILOT_DISPATCH_ENV, and the `_` prefix
# keeps it out of the mika#2508 operator-variable scan by construction.
: "${_PILOT_GH_TOKEN_FILE:=$HOME/.mika/pilot-gh-token}"
_PILOT_HELPER_CA="$HOME/.mitmproxy/mitmproxy-ca-cert.pem"
_PILOT_HELPER_LOG="/var/log/mika/pilot-helper.log"
# Bind target for the helper CA inside the sandbox. MUST be under /tmp
# (which is tmpfs — writable, allows new mount points) rather than /etc
# (already ro-bound before net_bwrap_args, so binds inside it fail with
# EROFS). See coherence audit Bug B (2026-08-05).
_PILOT_HELPER_CA_SANDBOX_PATH="/tmp/mika-pilot-ca/ca.pem"

# mika#2056: in-sandbox path for the COMBINED CA bundle (system trust store +
# mitmproxy CA), built by the entrypoint prologue and pointed at by
# GIT_SSL_CAINFO / SSL_CERT_FILE / CURL_CA_BUNDLE / REQUESTS_CA_BUNDLE. It is a
# SUPERSET of the system store — so ordinary verification of every non-MITM'd
# host (registries, LFS, codeload) is unchanged — with the mitmproxy CA added
# so git / gh / curl accept the host-side GitHub auth-injection MITM. This is
# why SSL_CERT_FILE is now safe to set (the mika#2039 warning against it was
# about REPLACING the system store; a superset does not).
_PILOT_COMBINED_CA_SANDBOX_PATH="/tmp/mika-pilot-ca/combined.pem"

# mika#2039: in-sandbox directory holding one 0600 file per secret. Under
# /run — a tmpfs the sandbox mounts — rather than /etc, which is already
# ro-bound by the time the secret args are expanded, so a nested bind there
# fails EROFS (same coherence-audit Bug B that put the helper CA under /tmp).
_PILOT_SECRET_DIR_SANDBOX="/run/mika-pilot-secrets"

# mika#2141: the pilot's git configuration, generated host-side and bound
# read-only into the sandbox. Under /run for the same reason as the secret dir
# above — /etc is already ro-bound when these args expand.
#
# This is the only GLOBAL git configuration the sandbox sees: `--tmpfs /home`
# blanks ~/.gitconfig and GIT_CONFIG_NOSYSTEM drops /etc/gitconfig. Keep that —
# the operator's real ~/.gitconfig may carry a credential helper, and AC3
# forbids one entering.
#
# It is NOT the only configuration git reads. `$PARENT_GIT/config` is bound
# read-only (it is what resolves the remote) and git reads repo-local config at
# HIGHER precedence than GIT_CONFIG_GLOBAL. So a `credential.helper`,
# `core.sshCommand`, or a competing `url.*.insteadOf` placed in the repository
# config would reach the sandbox and could override the rewrite written here.
# Today this repository's config carries none — checked, not assumed — and it
# is operator-owned and read-only from inside. Stating the boundary precisely
# matters more than stating it flatteringly: the flattering version of this
# comment is what let mika#2141 read as a decision for a month.
_PILOT_GITCONFIG_HOST="$HOME/.mika/state/pilot-gitconfig"
_PILOT_GITCONFIG_SANDBOX="/run/mika-pilot-git/config"

# Sandbox entrypoint prologue: re-export each secret file as an env var named
# after the file. Deriving the export name from the basename is what makes
# adding a second secret a zero-change operation here.
#
# POSIX sh only — no arrays, no `[[`. The constraint is portability, not a
# claim about this host: the string is executed by whatever `/bin/sh` resolves
# to inside the sandbox, which is bound from the host's /bin and can differ
# between deploy targets.
#
# Values round-trip byte-exactly EXCEPT for trailing newlines, which `$(cat)`
# strips. A GitHub PAT has none, so nothing is affected today — but a secret
# whose trailing newline is load-bearing (a PEM key, some base64 blobs) cannot
# use this channel unchanged, which qualifies the zero-change promise above.
#
# It names what it drops rather than continuing mutely. Under `--setenv` a
# missing token was visible in the launch argv; moving it into an in-sandbox
# loop would otherwise trade a launch-time failure for a silent one that only
# surfaces minutes later at `git push`. The stderr this writes is persisted by
# _dispatch_lib_exit_trap and folded into the callback, so the operator sees
# it. Posture stays fail-forward: a tokenless pilot can still do useful work
# up to the push, so this diagnoses rather than aborts.
#
# mika#2056 CA tail: when the mitmproxy CA is present (Phase 2b, GitHub auth
# injection active), build the combined CA bundle (system store + mitm CA) and
# point git / gh / curl / python at it. Guarded on the CA file so Phase 2a (no
# MITM) is untouched. The system store is discovered by probing the common
# distro locations; if none is found the mitm CA alone still lets git/gh reach
# GitHub through the MITM (the only host that presents the mitm cert), and the
# unset of the vars is skipped so nothing points at a partial bundle. POSIX sh.
_PILOT_SECRET_PROLOGUE="for _s in $_PILOT_SECRET_DIR_SANDBOX/*; do [ -e \"\$_s\" ] || continue; _n=\$(basename \"\$_s\"); if [ ! -r \"\$_s\" ]; then echo \"dispatch-lib: sandbox secret \$_n is unreadable — the pilot starts without it\" >&2; continue; fi; _v=\$(cat \"\$_s\"); [ -n \"\$_v\" ] || echo \"dispatch-lib: sandbox secret \$_n is empty — the pilot starts without it\" >&2; export \"\$_n=\$_v\"; done; unset _s _n _v; if [ -f $_PILOT_HELPER_CA_SANDBOX_PATH ]; then _sysca=''; for _c in /etc/ssl/certs/ca-certificates.crt /etc/pki/tls/certs/ca-bundle.crt /etc/ssl/cert.pem /etc/ssl/ca-bundle.pem; do [ -f \"\$_c\" ] && { _sysca=\"\$_c\"; break; }; done; if [ -n \"\$_sysca\" ] && cat \"\$_sysca\" $_PILOT_HELPER_CA_SANDBOX_PATH > $_PILOT_COMBINED_CA_SANDBOX_PATH 2>/dev/null; then export GIT_SSL_CAINFO=$_PILOT_COMBINED_CA_SANDBOX_PATH CURL_CA_BUNDLE=$_PILOT_COMBINED_CA_SANDBOX_PATH SSL_CERT_FILE=$_PILOT_COMBINED_CA_SANDBOX_PATH REQUESTS_CA_BUNDLE=$_PILOT_COMBINED_CA_SANDBOX_PATH; else export GIT_SSL_CAINFO=$_PILOT_HELPER_CA_SANDBOX_PATH; fi; unset _sysca _c; fi"

# --- mika#2029 : un démon qui porte du code d'egress ne survit plus à son code -
#
# Les deux lanceurs de démons hôtes de ce fichier demandent « quelqu'un
# écoute-t-il ? » et jamais « quelle version écoute ? ». Un démon lancé une fois
# sert indéfiniment, y compris après que `make install` a posé un code différent
# à côté de lui — mesuré trois fois (2026-08-29, 2026-09-11, 2026-10-16 : un
# `mitmdump` du 13 octobre portant des addons réinstallés le 16). L'écart le plus
# coûteux qu'un dépôt puisse porter : le refus d'egress de mika#2724 et la
# sentinelle de mika#2723 existent, leur CI est verte, et ils ne tournent pas.
#
# Le vol 2 a posé le mécanisme et câblé UN lanceur, celui du `mitmdump`. Le vol 3
# (mika#2780) câble le second, le relais d'egress — mesuré une fois de plus le
# 2026-10-18, où un `scripts/mika-pilot-egress-proxy` corrigé par mika#2778 était
# installé mais pas servi, et où il a fallu un `TERM` manuel par pid.
#
# LA CLÉ DU VERDICTEUR EST DONC UN ENDPOINT TYPÉ, `tcp:<port>` | `unix:<chemin>`,
# et non plus un port : le relais écoute sur un socket unix. D1 — un seul
# verdicteur plutôt qu'une fonction sœur, parce que deux verdicteurs
# dupliqueraient les trois lignes de log nommées que `T2029_VERDICT_BLOCK`
# compte, et les deux copies divergeraient le jour où l'une est touchée.
_PILOT_DAEMON_FRESH="fresh"
_PILOT_DAEMON_STALE="stale"
_PILOT_DAEMON_STALE_DEFERRED="stale_deferred"
_PILOT_DAEMON_UNDECIDABLE="undecidable"
_PILOT_DAEMON_STALE_UNSTOPPABLE="stale_unstoppable"

# PLAFOND D'ANCIENNETÉ d'un `<id>.log` orphelin — et non « un vol est récent »
# (mika#3031). Le détecteur de vol est l'appariement `.log` sans `.stderr` juste
# en dessous, et il n'a PAS de fenêtre : il est vrai pendant toute la durée du
# vol. Celle-ci sert uniquement à ce que les `.log` que plus aucun pilote n'écrit
# cessent de compter. Sans elle, un vol tué par SIGKILL — qui ne copie jamais son
# `.stderr` — différerait la relance POUR TOUJOURS, c'est-à-dire mika#2780
# réintroduit par le correctif de mika#3031.
#
# La dérivation, et ses deux marges :
#   - plancher — le plus grand plafond de silence d'un pilote VIVANT, que le
#     pilote écrit lui-même dans son `.log` : `toolWaitCeiling` =
#     `rateLimitCeiling` = 1 800 s. (`idleTimeout` vaut 480 s, non 300 : le
#     commentaire d'avant citait un budget que le pilote ne porte pas.) C'est
#     trois fois le plus long silence mesuré entre deux lignes d'un `.log`, 602 s.
#   - plafond — très loin sous le plus jeune `.log` orphelin MORT de l'hôte,
#     11,5 jours, soit 553 fois cette fenêtre.
# Le fossé entre les deux bornes est de trois ordres de grandeur : le placement
# ne demande aucun arbitrage fin.
_PILOT_DAEMON_SIBLING_WINDOW_SECONDS=1800

# Le pid qui SERT l'endpoint, jamais un pid dont la ligne de commande ressemble.
# Même raison qu'au canary (`--restart-relay`, qui tue par identité de socket) :
# `pgrep -f mitmdump` apparie aussi l'éditeur de l'opérateur, un grep, et ce
# script lui-même.
#
# S1 (mesure du groom de mika#2780, trois exécutions concordantes) — `fuser
# <chemin-de-socket-unix>` rend le pid du porteur dans la MÊME forme que
# `fuser -n tcp <port>` : pids sur stdout, libellé sur stderr, espaces de tête.
# La boucle de découpage ci-dessous n'a donc rien à apprendre du cas unix.
#
# S2 — `fuser` n'apparie QUE le porteur, jamais un client connecté : le client
# détient un socket anonyme d'un autre inode, pas celui qui est lié au chemin.
# C'est la mesure qui rend la forme sûre, parce qu'un client apparié ferait
# comparer le mtime du mauvais `/proc/<pid>` et ferait viser un PILOTE par le
# `TERM` de l'arrêteur.
#
# Le découpage porte sur le PREMIER `:` (`%%:*` / `#*:`), donc un chemin de
# socket qui en contiendrait un passe quand même.
_pilot_daemon_holder_pid() {   # $1 = `tcp:<port>` | `unix:<chemin>` ; écrit le premier pid, ou rien
    command -v fuser >/dev/null 2>&1 || return 1
    local _kind="${1%%:*}" _ref="${1#*:}" _out _pid
    case "$_kind" in
        tcp)  _out="$(fuser -n tcp "$_ref" 2>/dev/null)" || true ;;
        unix) _out="$(fuser "$_ref" 2>/dev/null)" || true ;;
        # D2 — un endpoint mal typé rend « porteur non identifiable », donc
        # `undecidable` chez le verdicteur : démon conservé, ligne de log. Un
        # `case` sans branche par défaut rendrait `fresh` EN SILENCE sur une
        # faute de frappe, c'est-à-dire la panne de ce ticket réintroduite par
        # son propre correctif.
        *)    return 1 ;;
    esac
    # R3 : `fuser` peut rendre plusieurs pids (un mitmdump qui a forké). On
    # découpe et on prend le PREMIER CHAMP — jamais une concaténation, qui
    # nommerait un processus qui n'existe pas. Les champs non numériques sont
    # écartés plutôt que supposés absents (fuser suffixe certains usages).
    for _pid in $_out; do
        case "$_pid" in
            ''|*[!0-9]*) continue ;;
        esac
        printf '%s' "$_pid"
        return 0
    done
    return 1
}

# Vrai dès qu'un fichier de code EXISTANT est plus récent que le démarrage du
# processus ; écrit alors le chemin du premier trouvé. Un fichier absent est
# SAUTÉ, pas compté : l'addon GitHub est facultatif par construction (son
# absence est déjà nommée plus bas) et le compter ici rendrait un verdict de
# péremption sur une cause qui n'en est pas une.
#
# D2 — le comparateur est l'ordre des mtimes, pas un condensé de contenu : pas
# d'époque à parser, pas de `CLK_TCK`, pas de format de `ps` à lire. LE COÛT EST
# ASSUMÉ : `make install` réécrit ces trois fichiers inconditionnellement
# (Makefile, `cp`+`mv` par-dessus la cible), donc tout deploy produit un verdict
# périmé, contenu identique ou non → UNE relance par démon et par deploy. C'est
# l'action souhaitée dans la quasi-totalité des cas : un deploy est l'instant même
# où l'on veut que le démon reprenne son code. Un comparateur par condensé serait
# exact, demanderait un sceau écrit au lancement, et serait aveugle au seul démon
# qui compte aujourd'hui — celui qui tourne depuis des jours et n'a rien scellé.
_pilot_daemon_code_is_newer() {   # $1 = pid, $2.. = fichiers
    local _pid="$1"
    shift
    # Pas de porteur lisible dans /proc (il vient de mourir, ou ce n'est pas
    # Linux) : on ne sait pas, et « on ne sait pas » n'est pas « périmé ».
    [ -d "/proc/$_pid" ] || return 1
    local _f
    for _f in "$@"; do
        [ -e "$_f" ] || continue
        if [ "$_f" -nt "/proc/$_pid" ]; then
            printf '%s' "$_f"
            return 0
        fi
    done
    return 1
}

# D4 — un pilote frère vole-t-il ? Tuer le `mitmdump` sous un pilote qui stream,
# c'est fabriquer la classe de panne que mika#2029 existe pour éteindre. Le
# signal SUR-APPROXIME « un frère vole », et c'est le bon sens de l'erreur : il
# diffère trop souvent, jamais trop peu. La déférence est auto-guérissante — le
# prochain dispatch sans frère en vol relance.
#
# mika#3031 — LE SIGNAL EST L'APPARIEMENT, PAS UNE FENÊTRE. Il cherchait la
# preuve d'un vol dans un `*.stderr` de moins de 300 s. Or le `.stderr` d'un
# pilote est copié APRÈS `PILOT_EXIT=$?` : il naît à la SORTIE, et pendant le vol
# il n'existe pas. Le signal était donc faux pendant TOUTE la durée de chaque
# vol, et vrai pendant les 300 s qui SUIVENT un vol fini — exactement à l'envers.
# Sept relances mesurées sont tombées sur un pilote vivant : les SEPT portent un
# `API Error 5xx` dans le `.log` du vol, 3 à 6 min après la coupure, et six ont
# fini en `PIPELINE FAILURE`.
#
# Ce que le pilote écrit PENDANT son vol, c'est son `<id>.log` : il naît au
# lancement et s'écrit jusqu'à la sortie. Mesuré sur trois vols, l'écart entre
# les deux naissances est de 4 min 32 s, 6 min 34 s et 7 min 50 s, et la
# naissance du `.stderr` tombe à la seconde sur la fin du pilote. Le signal est
# donc :
#
#     il existe un `<id>.log` dont le `<id>.stderr` n'existe pas.
#
# Sans fenêtre sur le vol lui-même, donc vrai quel que soit son âge — et c'est la
# bonne forme, parce que le mtime du `.log` suit les TOURS du pilote et non le
# temps mural : trois intervalles de plus de 300 s ont été mesurés sur un seul
# vol, dont un de 602 s. Un prédicat « `.log` écrit récemment » n'aurait que
# déplacé la panne.
#
# Trois sorties, pas deux :
#   0 — un frère vole ;
#   1 — aucun ;
#   2 — INDÉCIDABLE. `date -u -d` n'a aucun précédent dans ce fichier (son format
#       en a cinq, son option `-d` aucun) et échouerait sur un `date` non-GNU.
#       Les deux replis muets sont faux dans les deux sens : rendre « un frère
#       vole » gèle la relance pour toujours, rendre « aucun » réintroduit en
#       silence la panne de ce ticket. Le verdicteur mappe donc 2 sur
#       `undecidable` — démon conservé, cause nommée. Même raison que la branche
#       par défaut du `case` de la découverte du porteur, D2 ci-dessus.
_pilot_sibling_pilot_in_flight() {
    _pilot_log_dir; [ -d "$_PILOT_LOG_DIR" ] || return 1
    local _cut _logs _log
    # Coupure en ISO 8601 ABSOLU, jamais un offset relatif ni un `@epoch` : c'est
    # la seule forme que GNU `find` documente, et la seule mesurée correcte sous
    # les deux implémentations rencontrées sur ce parc (GNU findutils 4.10.0 et
    # bfs 4.1.1 — un `find` sur le PATH n'est pas forcément GNU). Un scan de la
    # suite refuse le retour des deux autres formes.
    _cut="$(date -u -d "-${_PILOT_DAEMON_SIBLING_WINDOW_SECONDS} seconds" \
        +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)" || true
    case "$_cut" in
        [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z) : ;;
        *)  echo "dispatch-lib: pilot_sibling_in_flight.undecidable \`date -u -d\` n'a pas rendu d'instant ISO 8601 — « un pilote frère vole-t-il ? » reste sans réponse (mika#3031)" >&2
            return 2 ;;
    esac
    # `find` reste le PRÉ-FILTRE : un seul processus pour les milliers d'entrées
    # du répertoire, là où apparier d'abord forkerait un test par `.log` orphelin
    # (878 sur l'hôte au moment de la mesure). L'appariement ne s'applique donc
    # qu'aux rares candidats que le plafond d'ancienneté laisse passer.
    _pilot_log_dir; _logs="$(find "$_PILOT_LOG_DIR" -maxdepth 1 -name '*.log' \
        -newermt "$_cut" 2>/dev/null)" || true
    [ -n "$_logs" ] || return 1
    while IFS= read -r _log; do
        [ -n "$_log" ] || continue
        # Le `.stderr` apparié existe : ce pilote est SORTI. Il n'a plus de tunnel
        # CONNECT à couper, donc il ne diffère rien.
        [ -e "${_log%.log}.stderr" ] && continue
        return 0
    done <<< "$_logs"
    return 1
}

# Le verdict, et la ligne nommée qui va avec. N'AGIT PAS, ne refuse rien : il
# écrit un des jetons sur stdout et laisse l'appelant décider. `fresh` est
# silencieux — une ligne par dispatch sur l'état nominal noierait les autres, et
# le nominal est déjà ce que ce fichier fait depuis toujours.
#
# D5 : chaque cause a son jeton, parce que chacune appelle un geste différent
# (ou aucun). Précédent maison explicite : `binary_missing` vs `unreachable`
# quelques dizaines de lignes plus haut.
_pilot_daemon_freshness() {   # $1 = nom lisible, $2 = endpoint typé, $3.. = fichiers de code
    local _label="$1" _endpoint="$2"
    shift 2
    local _pid _newer _sib _cause=""
    # Les DEUX causes d'indécidabilité sortent par la même émission, en bas : la
    # ligne nommée `undecidable` reste unique, donc le compte de trois lignes
    # nommées que `T2029_VERDICT_BLOCK` épingle ne bouge pas, et les deux causes
    # ne peuvent pas diverger le jour où l'une est touchée (D1 ci-dessus).
    if ! _pid="$(_pilot_daemon_holder_pid "$_endpoint")"; then
        _cause="$_label écoute sur $_endpoint mais son porteur n'est pas identifiable (fuser absent, endpoint sans porteur lisible, ou endpoint mal typé)"
    elif _newer="$(_pilot_daemon_code_is_newer "$_pid" "$@")"; then
        _pilot_sibling_pilot_in_flight; _sib=$?
        case "$_sib" in
            0)  printf '%s' "$_PILOT_DAEMON_STALE_DEFERRED"
                echo "dispatch-lib: pilot_daemon_freshness.stale_deferred $_label (pid $_pid) est périmé mais un pilote frère vole — relance différée au prochain dispatch (mika#2029)" >&2
                return 0 ;;
            # mika#3031 — le signal lui-même est sans réponse (il a déjà nommé sa
            # cause sur stderr). Ni « un frère vole » ni « aucun » : les deux
            # seraient un repli muet sur une question posée et non résolue.
            2)  _cause="$_label (pid $_pid) est périmé mais « un pilote frère vole-t-il ? » est resté sans réponse (voir la ligne pilot_sibling_in_flight.undecidable ci-dessus)" ;;
            *)  printf '%s' "$_PILOT_DAEMON_STALE"
                echo "dispatch-lib: pilot_daemon_freshness.stale $_label (pid $_pid) a démarré avant l'installation de $(basename "$_newer") — relance (mika#2029)" >&2
                return 0 ;;
        esac
    else
        printf '%s' "$_PILOT_DAEMON_FRESH"
        return 0
    fi
    printf '%s' "$_PILOT_DAEMON_UNDECIDABLE"
    echo "dispatch-lib: pilot_daemon_freshness.undecidable $_cause — démon conservé (mika#2029)" >&2
    return 0
}

# Le port accepte-t-il une connexion ? Jumelle TCP de
# `_pilot_egress_sock_connectable`, et comme elle le port passe par argv, jamais
# interpolé dans la source python. Elle DOUBLE délibérément les deux sondes
# inline de `_ensure_pilot_helper` : les refactorer élargirait le diff sur le seul
# chemin que ce vol modifie vraiment, pour un gain cosmétique.
_pilot_daemon_port_connectable() {   # $1 = port, $2 = timeout (défaut 0.25 s)
    python3 -c '
import socket, sys
s = socket.socket()
s.settimeout(float(sys.argv[2]))
try:
    s.connect(("127.0.0.1", int(sys.argv[1])))
    s.close()
except OSError:
    sys.exit(1)
' "$1" "${2:-0.25}" 2>/dev/null
}

# C2 — l'aiguilleur des deux sondes de connectabilité, sur la même clé typée que
# la découverte du porteur. Les deux sondes existent déjà et ne sont pas
# touchées.
#
# `_pilot_egress_sock_connectable` est définie PLUS BAS dans ce fichier : en
# bash une fonction est résolue à l'appel et non à la définition, donc la
# référence avant définition est légale. Dit ici pour qu'un relecteur ne la lise
# pas à l'envers, comme un appel à une fonction manquante.
_pilot_daemon_endpoint_connectable() {   # $1 = endpoint typé, $2 = timeout (défaut 0.25 s)
    case "${1%%:*}" in
        tcp)  _pilot_daemon_port_connectable "${1#*:}" "${2:-0.25}" ;;
        unix) _pilot_egress_sock_connectable "${1#*:}" "${2:-0.25}" ;;
        *)    return 1 ;;   # D2, même raison qu'à la découverte du porteur
    esac
}

# L'arrêt, par identité d'endpoint. TERM au porteur de l'endpoint, puis ATTENTE BORNÉE
# de la libération : sans cette attente le lanceur rebind trop tôt, échoue sur
# « address in use », et la relance laisse le trou qu'elle devait fermer.
#
# Pas de `KILL` après le `TERM` : un `mitmdump` qui ignore un TERM est un état
# que personne n'a mesuré, et une escalade de signal se déciderait sur une
# mesure, pas sur un plan.
#
# D6 — si l'endpoint répond toujours après la fenêtre, on N'INSISTE PAS et l'on
# rend != 0 : l'appelant conserve l'ancien démon. Un démon périmé qui sert vaut
# mieux qu'un endpoint orphelin, parce que la posture héritée du lanceur
# laisserait partir le pilote sans chaîne Anthropic du tout — c'est-à-dire
# exactement la panne que ce ticket éteint.
#
# S4 (mika#2780) — sur un socket unix, l'attente termine bien : le chemin survit
# au `TERM` mais `connect()` échoue aussitôt en `ECONNREFUSED`, donc la sonde
# conclut à la mort du porteur au lieu de tourner jusqu'à sa fenêtre pleine.
# C'est précisément ce qu'un test sur `[ -S ]` ne saurait pas faire (mika#2041).
_pilot_daemon_restart_by_endpoint() {   # $1 = endpoint typé, $2 = nom lisible
    local _endpoint="$1" _label="$2"
    local _kind="${_endpoint%%:*}" _ref="${_endpoint#*:}"
    command -v fuser >/dev/null 2>&1 || return 1
    case "$_kind" in
        tcp)  fuser -k -n tcp "$_ref" 2>/dev/null || true ;;
        # M7 — la forme que `scripts/canary-pilot-containment --restart-relay`
        # emploie déjà pour ce socket précis, et pour la même raison qu'elle y
        # est commentée : tuer par identité de socket, jamais par `pkill -f`.
        unix) fuser -k "$_ref" 2>/dev/null || true ;;
        *)    return 1 ;;   # D2
    esac
    local _deadline=$((SECONDS + 3))
    while [ "$SECONDS" -lt "$_deadline" ]; do
        _pilot_daemon_endpoint_connectable "$_endpoint" || return 0
        sleep 0.1
    done
    if _pilot_daemon_endpoint_connectable "$_endpoint"; then
        echo "dispatch-lib: pilot_daemon_freshness.stale_unstoppable $_label tient toujours $_endpoint 3s après un TERM — démon périmé conservé plutôt qu'un endpoint orphelin (mika#2029)" >&2
        return 1
    fi
    return 0
}

# Idempotent helper daemon launcher for the anthropic api chain
# (2026-08-05, Vincent-authorized). Chained from the front egress proxy
# when a CONNECT to api.anthropic.com is seen.
_ensure_pilot_helper() {
    if [ ! -x "$_PILOT_HELPER_BIN" ]; then
        echo "dispatch-lib: pilot helper binary not found at $_PILOT_HELPER_BIN — chained tunnel disabled" >&2
        return 1
    fi
    if [ ! -f "$_PILOT_HELPER_ADDON" ]; then
        echo "dispatch-lib: pilot helper addon not found at $_PILOT_HELPER_ADDON" >&2
        return 1
    fi
    # mika#2056: the GitHub auth-injection addon is loaded into the SAME
    # mitmdump. Missing it would silently drop back to a sandbox with no way to
    # authenticate to GitHub (the token is gone), so surface it loudly — but do
    # not abort: an Anthropic-only run is still useful, and the pilot's GitHub
    # calls will 503 visibly at the addon rather than hang.
    if [ ! -f "$_PILOT_GH_HELPER_ADDON" ]; then
        echo "dispatch-lib: github auth addon not found at $_PILOT_GH_HELPER_ADDON — GitHub host-side injection disabled (run 'make install')" >&2
    fi
    # Liveness probe: TCP port accepts a connection.
    if python3 -c "
import socket
s = socket.socket()
s.settimeout(1)
try:
    s.connect(('127.0.0.1', $_PILOT_HELPER_PORT))
    s.close()
except OSError:
    exit(1)
" 2>/dev/null; then
        # mika#2029 : la sonde de vivacité reste le juge de « quelqu'un
        # écoute » ; le verdict de fraîcheur décide seulement SI L'ON RETOURNE
        # ou si l'on retombe dans le lanceur déjà écrit. Il ne se pose qu'APRÈS
        # les trois chemins d'erreur ci-dessus, donc il n'est jamais interrogé
        # sur un fichier dont l'absence a déjà été nommée.
        case "$(_pilot_daemon_freshness mitmdump "tcp:$_PILOT_HELPER_PORT" \
                    "$_PILOT_HELPER_ADDON" "$_PILOT_GH_HELPER_ADDON" "$_PILOT_HELPER_BIN")" in
            "$_PILOT_DAEMON_STALE")
                # Pas de `return` : on retombe dans le lancement + la sonde de
                # bind bornée ci-dessous, inchangés. Un helper qui ne revient
                # pas produit donc la ligne `failed to bind` existante et la
                # POSTURE HÉRITÉE du site d'appel (`_ensure_pilot_helper || true`
                # dans _run_pilot_sandboxed) : le dispatch continue. C'est la
                # même posture qu'un helper simplement mort — ce vol n'en
                # invente pas une, et n'ajoute AUCUN chemin de refus.
                _pilot_daemon_restart_by_endpoint "tcp:$_PILOT_HELPER_PORT" mitmdump || return 0
                ;;
            *) return 0 ;;
        esac
    fi
    mkdir -p "$(dirname "$_PILOT_HELPER_LOG")" 2>/dev/null || true
    # mika#2056: load the GitHub addon too, when present. mitmdump accepts
    # repeated --scripts; each addon inspects flow.request.host and ignores
    # what is not its own, so the two never collide.
    local -a _helper_addon_args=(--scripts "$_PILOT_HELPER_ADDON")
    if [ -f "$_PILOT_GH_HELPER_ADDON" ]; then
        _helper_addon_args+=(--scripts "$_PILOT_GH_HELPER_ADDON")
    fi
    nohup "$_PILOT_HELPER_BIN" \
        --listen-host 127.0.0.1 --listen-port "$_PILOT_HELPER_PORT" \
        "${_helper_addon_args[@]}" \
        --set stream_large_bodies=10m \
        --set http2=true \
        --set flow_detail=0 \
        >>"$_PILOT_HELPER_LOG" 2>&1 </dev/null &
    disown 2>/dev/null || true
    local i=0
    while [ $i -lt 40 ]; do
        if python3 -c "
import socket
s = socket.socket()
s.settimeout(0.1)
try:
    s.connect(('127.0.0.1', $_PILOT_HELPER_PORT))
    s.close()
except Exception:
    exit(1)
" 2>/dev/null; then
            break
        fi
        sleep 0.1
        i=$((i + 1))
    done
    if [ $i -eq 40 ]; then
        echo "dispatch-lib: pilot helper failed to bind :$_PILOT_HELPER_PORT within 4s" >&2
        return 1
    fi
    if [ ! -f "$_PILOT_HELPER_CA" ]; then
        echo "dispatch-lib: pilot helper CA cert not found at $_PILOT_HELPER_CA" >&2
        return 1
    fi
    echo "dispatch-lib: pilot helper launched (:$_PILOT_HELPER_PORT, log $_PILOT_HELPER_LOG)" >&2
    return 0
}


# True when something is actually listening on the unix socket at $1.
#
# Neither the file's existence nor its type is enough. A kill does not unlink a
# unix socket, so the path survives its owner as an orphan that satisfies
# `[ -S ]` and refuses connect(). Asking the file-type question where the
# question is "is anyone listening" is what let mika#2041's incident run silent:
# the launcher affirmed a proxy that had already died.
#
# The path goes through argv, never interpolated into the python source -- a
# quote in the path would otherwise be a syntax error in the probe itself.
# $2 is the connect timeout in seconds (default 1). The wait loop below passes
# a short one: an orphan refuses instantly, but a socket whose owner is wedged
# or whose listen backlog is full blocks for the whole timeout, and this runs
# on the critical path of every dispatch.
_pilot_egress_sock_connectable() {
    [ -S "$1" ] || return 1
    python3 -c '
import socket, sys
s = socket.socket(socket.AF_UNIX)
s.settimeout(float(sys.argv[2]))
try:
    s.connect(sys.argv[1])
    s.close()
except OSError:
    sys.exit(1)
' "$1" "${2:-1}" 2>/dev/null
}

# Idempotent host-side egress proxy launcher. Runs once per host; on subsequent
# calls, verifies the daemon is alive and returns.
#
# POSTURE: FAIL-CLOSED (mika#2049, operator decision of 2026-09-20 — option 1,
# taken by Vincent after a bearing from Prime). Egress unavailable ⇒ the dispatch
# is refused; the pilot never leaves without its network cut. The escape-hatch
# variant (option 2) was ruled out in writing: « it recreates the fail-open under
# another name, and a WARN under load is read by nobody. » There is therefore NO
# environment variable that lifts the refusal.
#
# Until 2026-09-20 this returned 1 on every cause and the caller read that 1 as
# "launch in Phase 2a" — filesystem cut kept, NETWORK OPEN. The written
# justification was #1894's deploy window, closed long since; the posture was
# inherited rather than decided. What is being protected is a hostname allowlist
# applied to an autonomous agent executing code it wrote itself, so "failing
# open" means the control is lifted at the exact moment it cannot start.
#
# THIS FUNCTION DOES NOT DECIDE — it reports. The return code is unchanged (0 =
# the relay serves, 1 = it does not; `scripts/canary-pilot-containment
# --ensure-relay` depends on it) and the cause is posted in
# `$_PILOT_EGRESS_ABORT`, on the exact model of `$_PILOT_GITDIR_BIND_ABORT`. The
# refusal itself belongs to `_run_pilot_sandboxed`, which is the only place that
# knows a pilot was about to be launched.
_ensure_pilot_egress_proxy() {
    # NOT `local`: bash `local` is invisible to the caller, and the caller is
    # where the operator-facing refusal is built (same reasoning, same shape as
    # `_PILOT_SANDBOX_REFUSAL`). Cleared on entry so a stale value from an
    # earlier call in the same shell can never be read as this call's verdict.
    _PILOT_EGRESS_ABORT=""
    if [ ! -x "$_PILOT_EGRESS_PROXY_BIN" ]; then
        _PILOT_EGRESS_ABORT="$_PILOT_EGRESS_MOTIF_BINARY_MISSING"
        # mika#2049: the message no longer says "falling back to fs-only" —
        # nothing falls back any more, and Signal S (mika#2050) greps that exact
        # string to count dispatches that ran WITHOUT the network cut. Leaving it
        # would make an instrument report a population that can no longer exist.
        # Each cause now carries its own stable token, which is the half
        # mika#2050 had to document as missing: `pilot_egress_guard.unreachable`
        # covered the bind timeout alone, so an operator using it as the
        # predicate read a nominal regime on a fleet whose proxy binary was never
        # deployed.
        echo "dispatch-lib: pilot_egress_guard.binary_missing mika-pilot-egress-proxy not found at $_PILOT_EGRESS_PROXY_BIN — refusing the dispatch (mika#2049)" >&2
        return 1
    fi
    # Liveness probe: is anyone actually listening?
    if _pilot_egress_sock_connectable "$_PILOT_EGRESS_SOCK"; then
        # mika#2780 : la sonde de vivacité reste le juge de « quelqu'un
        # écoute » ; le verdict de fraîcheur décide seulement SI L'ON RETOURNE
        # ou si l'on retombe dans le lanceur déjà écrit. Même placement que pour
        # le `mitmdump` : APRÈS le contrôle `[ ! -x "$_PILOT_EGRESS_PROXY_BIN" ]`
        # ci-dessus, donc la fraîcheur n'est jamais interrogée sur un binaire
        # dont l'absence a déjà été nommée.
        #
        # D3 — UN SEUL fichier de code. Le relais n'importe que la bibliothèque
        # standard et ne forke pas (mesuré au groom). Le seul autre fichier
        # qu'il ouvre, `~/.claude/.credentials.json`, est une DONNÉE : il est
        # réécrit à chaque rafraîchissement de jeton OAuth, donc le compter
        # relancerait le relais — et couperait les tunnels CONNECT en vol — à un
        # rythme sans rapport avec une version de code.
        case "$(_pilot_daemon_freshness pilot-egress-proxy \
                    "unix:$_PILOT_EGRESS_SOCK" "$_PILOT_EGRESS_PROXY_BIN")" in
            "$_PILOT_DAEMON_STALE")
                # `|| return 0` ET `_PILOT_EGRESS_ABORT` LAISSÉ VIDE : c'est la
                # différence qui compte avec le `mitmdump`. Ici un `return 1`
                # serait un REFUS DE DISPATCH (posture fail-closed de mika#2049),
                # et un démon périmé qui sert ne justifie pas de refuser.
                #
                # Pas de `return` sur le chemin nominal : on retombe dans le
                # lancement + la sonde de bind bornée ci-dessous, inchangés. Un
                # relais qui ne revient pas produit donc la ligne
                # `pilot_egress_guard.unreachable` existante et le refus qui
                # existait déjà pour un relais mort. Ce vol n'invente aucune
                # posture et n'ajoute AUCUN chemin de refus ; il rend seulement
                # un chemin existant atteignable par une cause nouvelle.
                _pilot_daemon_restart_by_endpoint \
                    "unix:$_PILOT_EGRESS_SOCK" pilot-egress-proxy || return 0
                ;;
            *) return 0 ;;   # already alive
        esac
    fi
    # Launch as detached daemon. Log to /var/log/mika/ if writable, else to
    # /tmp -- never to stderr, whatever the previous comment here claimed.
    # Overridable so a test run cannot append fake-proxy output into the
    # operational log -- that file is the incident-diagnosis surface, and
    # mika#2041 was diagnosed by reading it. Default is unchanged.
    local log_dir="${MIKA_PILOT_EGRESS_LOG_DIR:-/var/log/mika}"
    local log_file
    if [ -w "$log_dir" ] || mkdir -p "$log_dir" 2>/dev/null; then
        log_file="$log_dir/pilot-egress-proxy.log"
    else
        log_file="/tmp/mika-pilot-egress-proxy.log"
    fi
    # The relay is a long-lived daemon that outlives the dispatch launching it,
    # so it starts from an empty environment plus the allowlist above rather
    # than inheriting the task's. `env` execs the relay in place: `$!` is still
    # the relay's own pid, which the failure message below relies on.
    local -a relay_env=()
    local relay_var
    for relay_var in "${_PILOT_EGRESS_RELAY_ENV_ALLOWLIST[@]}"; do
        [ -n "${!relay_var+x}" ] && relay_env+=("$relay_var=${!relay_var}")
    done
    nohup env -i "${relay_env[@]}" "$_PILOT_EGRESS_PROXY_BIN" --host-unix --socket "$_PILOT_EGRESS_SOCK" \
        >>"$log_file" 2>&1 </dev/null &
    # mika#2051: captured HERE, not read from `$!` further down, because the
    # failure path below needs it -- and that path is the only one this ticket
    # exists to diagnose. `$!` still holds this pid at both later sites (nothing
    # backgrounds in between: the connectability probe runs python3 in the
    # FOREGROUND), so this is not a bug fix; it is the value being needed
    # earlier than it was read.
    local proxy_pid=$!
    disown 2>/dev/null || true
    # Wait for the proxy to actually accept a connection (bounded). Testing
    # for the socket FILE here is what made the fallback below unreachable in
    # the one scenario that needs it: an orphaned path satisfies `[ -S ]`
    # immediately, so the loop exited on its first iteration and the launcher
    # declared success over a proxy that was already dead (mika#2041).
    #
    # Bounded on wall clock, not on an iteration count: each probe can itself
    # block for its connect timeout, so counting iterations would let the real
    # budget drift far past what the failure message claims -- and this sits on
    # the critical path of every dispatch.
    local deadline=$((SECONDS + 3))
    while [ "$SECONDS" -lt "$deadline" ] \
        && ! _pilot_egress_sock_connectable "$_PILOT_EGRESS_SOCK" 0.25; do
        sleep 0.1
    done
    if ! _pilot_egress_sock_connectable "$_PILOT_EGRESS_SOCK" 0.25; then
        _PILOT_EGRESS_ABORT="$_PILOT_EGRESS_MOTIF_BIND_TIMEOUT"
        # See the sibling message above on why "falling back to fs-only" is gone.
        #
        # mika#2051: the pid is the JOINT. The proxy stamps its own pid on its
        # first line (`pilot_egress_startup.begin pid=<pid>`, mika#2086), so the
        # key already existed on one side and was simply not printed on the
        # other -- leaving the operator to join a per-dispatch `.stderr` to a
        # cumulative proxy log by timestamp. That is the friction that made the
        # 2026-08-29 diagnosis expensive. No new correlation id: inventing one
        # would be a second vocabulary for a join the pid already makes, and it
        # would have to survive `nohup`.
        #
        # Placed BEFORE the em dash on purpose: the dash separates the finding
        # (this identified proxy did not bind) from its consequence (the
        # dispatch is refused). The pid qualifies the finding. The published
        # predicates bite on the `^dispatch-lib: ` anchor and the contiguous
        # token, both untouched -- see `_egress_guard_line` in the test suite,
        # which asserts the invariant and deliberately not this position.
        echo "dispatch-lib: pilot_egress_guard.unreachable pilot-egress-proxy failed to bind $_PILOT_EGRESS_SOCK within 3s (pid $proxy_pid) — refusing the dispatch (mika#2049)" >&2
        return 1
    fi
    echo "dispatch-lib: pilot-egress-proxy launched (pid $proxy_pid, log $log_file)" >&2
    return 0
}

# --- mika#2049: the refusal, its stamp, and its escalation -------------------

# The remedy sentence for one motive. The refusal text has to name BOTH the cause
# and the gesture (R2): an operator reading `CONTAINMENT REFUSAL` at 3am needs to
# know which organ to repair, and the two causes call for opposite gestures.
_pilot_egress_remedy() {
    case "$1" in
        "$_PILOT_EGRESS_MOTIF_BINARY_MISSING")
            printf '%s' "The egress relay binary is absent from $_PILOT_EGRESS_PROXY_BIN. Deploy it with \`make install\` on the dispatch host, then re-dispatch."
            ;;
        "$_PILOT_EGRESS_MOTIF_BIND_TIMEOUT")
            printf '%s' "The egress relay did not bind $_PILOT_EGRESS_SOCK within 3s. Restart it with \`scripts/canary-pilot-containment --restart-relay\`, read \${MIKA_PILOT_EGRESS_LOG_DIR:-/var/log/mika}/pilot-egress-proxy.log (or /tmp/mika-pilot-egress-proxy.log) for why it died, then re-dispatch."
            ;;
        *)
            # Unreachable through the two motives above, and deliberately not a
            # silent empty string: a refusal whose remedy is blank sends the
            # operator looking for a bug in the wrong organ.
            printf '%s' "Cause unrecognised by \`_pilot_egress_remedy\` — see the dispatch stderr log, then runbook docs/operator/pilot-egress-relay.md."
            ;;
    esac
}

# Escalate on a channel someone actually reads (R3), deterministically — no LLM
# turn, no prompt instruction (`feedback_prompt_enforcement_empirically_confirmed_at_loop_substrate`).
#
# `|| true` EVERYWHERE, and the order is the point: the refusal is the
# protection, the alert is the information, and an alert that fails must never
# hand the launch back to the pilot.
#
# WHAT THIS SITE CHOOSES NOT TO READ: since mika#3125 `mika notify --channel
# telegram` exits NON-ZERO when the delivery fails, naming the cause, the gateway
# address it targeted and the session the notification sits in
# (crates/mika-cli/src/commands/notify.rs). The signal exists. This call site
# discards it on purpose — `|| true` and `>/dev/null 2>&1` stay, for the reason
# above and unchanged: the refusal is the protection, the alert is the
# information, and an alert that fails must never hand the launch back to the
# pilot. So the right reading of the silence here is "nobody asked", never "there
# is nothing to ask": an operator diagnosing a mute channel replays the same
# command by hand and gets the cause.
#
# What makes the channel real is still a DEPLOYMENT-TIME precondition — the
# `mika` agent must carry a non-null `chat_id` in `customer_config` — checked in
# the runbook, not on the critical path of every dispatch. The notification is
# written to the DB BEFORE the send is attempted, so a dead gateway still leaves
# the line in session 00000000-0000-0000-0000-700000710717; that is what makes
# halt (c) of the plan decidable.
_pilot_egress_notify() {
    local severity="$1" text="$2"
    if ! command -v mika >/dev/null 2>&1; then
        echo "dispatch-lib: \`mika\` not on PATH — egress escalation not emitted: $text" >&2
        return 0
    fi
    mika notify --channel telegram --severity "$severity" --text "$text" >/dev/null 2>&1 || true
    return 0
}

# Record the outage and escalate ONCE per episode (R4).
#
# Deduplication is by the stamp's presence, not by a counter: a proxy outage
# spanning an hour produces one alert, not one per dispatch. The stamp is also
# what gardes A and B read to stop consuming tickets' re-drive budget, which is
# why its CONTENT is read (unlike `auto-pull-stop`, mika#2329, whose content is
# deliberately never read) — the engine needs the age to decide staleness.
_pilot_egress_mark_down() {
    local motif="$1" remedy="$2" was_down=0
    [ -f "$_PILOT_EGRESS_DOWN_STAMP" ] && was_down=1

    mkdir -p "$(dirname "$_PILOT_EGRESS_DOWN_STAMP")" 2>/dev/null || true
    # `<RFC3339-UTC> <motif>`, one line. Written on every refusal (refreshing the
    # timestamp), so the engine's staleness window measures the LAST refusal
    # rather than the first — without that refresh a long outage would look stale
    # after one TTL and gardes A/B would stop biting for the rest of it.
    printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$motif" \
        > "$_PILOT_EGRESS_DOWN_STAMP" 2>/dev/null \
        || echo "dispatch-lib: could not write the egress-down stamp at $_PILOT_EGRESS_DOWN_STAMP — the engine will keep consuming tickets' re-drive budget during this outage (mika#2049)" >&2

    if [ "$was_down" -eq 0 ]; then
        _pilot_egress_notify escalate \
            "🚨 Egress relay DOWN — pilot dispatch refused (fail-closed, mika#2049). Cause: $motif. $remedy Tickets are NOT being parked; the loop resumes on its own once the relay serves again."
    fi
}

# The relay serves. If it did not last time, say so and clear the stamp.
#
# An announced resumption is half of R4: a rail that restarts without saying so
# leaves the operator facing a silence they cannot tell from a persistent outage.
# Modelled on `auto_pull_stop_armed` / `auto_pull_stop_lifted` (mika#2329) — a
# transition, never a repeated state.
_pilot_egress_mark_up() {
    [ -f "$_PILOT_EGRESS_DOWN_STAMP" ] || return 0
    rm -f "$_PILOT_EGRESS_DOWN_STAMP" 2>/dev/null || true
    echo "dispatch-lib: pilot_egress_guard.recovered egress relay is serving again — dispatch resumed (mika#2049)" >&2
    _pilot_egress_notify info \
        "✅ Egress relay back up — pilot dispatch resumed (mika#2049). No action needed on tickets."
}

# Passthrough env allowlist: after `--clearenv`, these vars are re-injected
# via `--setenv` when present in the parent env. Deliberately narrow — any
# non-listed var (AWS_*, NPM_TOKEN, ATLASSIAN_API_TOKEN, non-MIKA_
# OPENAI_/ANTHROPIC_, etc.) is DROPPED by --clearenv and does not reach the
# sandbox. `ANTHROPIC_LOG_FILE` is the pilot transcript hook (mika#1705).
# `MIKA_LOG_PILOT_TRANSCRIPTS` gates transcript.
#
# NOTHING SECRET GOES IN THIS LIST (mika#2039). `--setenv NAME VALUE` puts the
# value in bwrap's argv, and /proc/<pid>/cmdline is world-readable — `ps` is
# enough. A secret belongs in _PILOT_SANDBOX_SECRET_ALLOWLIST below.
#
# Audit of every value still reaching `--setenv`, so a future addition is
# weighed rather than assumed (mika#2039 R6):
#   * HOME PATH USER LOGNAME SHELL TERM LANG LC_ALL TMPDIR HOSTNAME
#       — POSIX environment, non-secret by definition.
#   * ANTHROPIC_LOG_FILE, MIKA_LOG_PILOT_TRANSCRIPTS
#       — a path and a boolean gate. No credential material.
#   * the `net_setenv_args` producer below adds HTTPS_PROXY / HTTP_PROXY /
#     NO_PROXY / ANTHROPIC_BASE_URL / CLAUDE_CODE_API_BASE_URL (localhost
#     URLs), MIKA_PILOT_CONTAINED ("1"), NODE_EXTRA_CA_CERTS (a path), and
#     ANTHROPIC_API_KEY and GH_TOKEN (mika#2572). Those last two are safe ONLY
#     because neither carries a credential: ANTHROPIC_API_KEY carries the
#     literal placeholder `proxy-managed-no-secret`, and GH_TOKEN carries the
#     per-spawn EGRESS SENTINEL `proxy-managed-no-secret-<32 hex>` (mika#2716)
#     — a value the host draws and registers, never a token. The real
#     credentials are injected host-side by the egress proxy and never cross
#     the bwrap boundary. Putting a real value in either would re-open this
#     defect; scripts/verify-no-secret-in-setenv.sh fails if it ever changes,
#     and it checks the sentinel's PROVENANCE too (the exempted variable may
#     not be assigned from any credential).
_PILOT_SANDBOX_ENV_ALLOWLIST=(
    HOME PATH USER LOGNAME SHELL TERM LANG LC_ALL TMPDIR HOSTNAME
    ANTHROPIC_LOG_FILE MIKA_LOG_PILOT_TRANSCRIPTS
)

# Secret passthrough allowlist (mika#2039). These NEVER travel via `--setenv`.
# Each one is handed to bwrap on a file descriptor and materialised as a 0600
# read-only file under $_PILOT_SECRET_DIR_SANDBOX; $_PILOT_SECRET_PROLOGUE
# re-exports it inside the sandbox.
#
# mika#2056: this list is now EMPTY. `GH_TOKEN` was the sole entry, and it is
# removed — the file channel it used is deleted, not stacked beside the new
# mechanism. The sandbox no longer holds any GitHub credential in its
# environment or on its filesystem — since mika#2572 its environment carries a
# `GH_TOKEN` NAME, set to a non-secret value so gh does not refuse to start,
# never a token VALUE. Since mika#2716 that value is no longer a static
# literal but the per-spawn egress sentinel `_stage_pilot_egress_sentinel`
# draws and registers host-side, so a later flight can tell a pilot's own `gh`
# from a `cargo test` that overwrote GH_TOKEN with a fake; `git push` and the
# `gh` CLI reach GitHub through the egress-proxy MITM, which injects the
# credential host-side
# (mika-pilot-github-auth-addon.py). This is the same invariant the Anthropic
# key already has — "the sandbox NEVER holds secret material" — now extended to
# GitHub. A compromised in-sandbox dependency can no longer read the PAT,
# exfiltrate it to an allowlisted host, or push to arbitrary repos with it.
#
# The channel MACHINERY below is kept intact and generic (it still fires for
# any name added here) — mika#2039's --ro-bind-data secret-file path is not
# removed, only unused by default. Adding a genuinely sandbox-held secret in
# future is still a one-line change here.
_PILOT_SANDBOX_SECRET_ALLOWLIST=(
)

# mika#2056: stage the current GitHub token host-side for the egress-proxy
# MITM addon to inject. Written 0600 to a host-only path that is NEVER bound
# into the sandbox — the sandbox reaches GitHub through the proxy and never
# holds the token itself. Refreshed on every dispatch so a rotated
# App-installation token reaches the (long-lived, shared) mitmdump daemon: the
# addon mtime-caches this file, exactly as the Anthropic addon mtime-caches the
# CLI-refreshed ~/.claude/.credentials.json.
#
# xtrace is suppressed around the write and restored after — the whole dispatch
# runs under `set -x` with BASH_XTRACEFD, and an unbracketed `printf` of the
# token would otherwise land `+ printf %s <token>` in the trace file that
# _emit_callback tails back to the caller (same discipline as the secret
# block). `printf` is the bash builtin; /usr/bin/printf would put the value in
# an argv. Fail-open: a write failure degrades to the addon's env fallback, it
# never aborts the dispatch.
_stage_pilot_gh_token() {
    local _xtrace_was_on=0
    case "$-" in *x*) _xtrace_was_on=1 ;; esac
    { set +x; } 2>/dev/null
    if [ -n "${GH_TOKEN:-}" ]; then
        mkdir -p "$(dirname "$_PILOT_GH_TOKEN_FILE")" 2>/dev/null || true
        ( umask 077; printf '%s' "$GH_TOKEN" > "$_PILOT_GH_TOKEN_FILE" ) 2>/dev/null || \
            echo "dispatch-lib: could not stage GitHub token to $_PILOT_GH_TOKEN_FILE — github auth injection falls back to the mitmdump process env" >&2
    fi
    if [ "$_xtrace_was_on" -eq 1 ]; then
        set -x
    fi
}

# mika#2716: the pilot's EGRESS SENTINEL. The value the sandbox's GH_TOKEN
# carries stops being a static literal and becomes a per-spawn, non-guessable
# one that the host registers — so the egress proxy can tell a pilot's own `gh`
# (which presents the sentinel it was given) from a `cargo test` that overwrote
# GH_TOKEN with a fake and believed it was talking to a mock (mika#2713).
#
# WHY THE CREDENTIAL CHANNEL AND NOT A DEDICATED HEADER. The ticket proposed an
# `X-Mika-Egress-Sentinel` header; it is not implementable. `gh` offers no
# environment channel for an arbitrary header (only `gh api -H`, per call) while
# `git` does (`http.extraHeader`), so the two clients the pilots actually use
# share NO common header channel — and a `gh` shim on the sandbox PATH would be
# borrowed by `cargo test` just the same, attesting THE SANDBOX rather than the
# legitimate path. The credential is the one channel both clients already
# present, and — decisively — it is the channel the incident OVERWRITES: the
# mika#2713 signature is a test posing a fake token, which destroys its own
# sentinel by its own hand. A dedicated header would survive that overwrite
# intact, the proxy would still inject, and the incident would recur.
#
# THREAT MODEL, stated so it is not over-promised. The sentinel travels in the
# sandbox's environment, so `cat /proc/self/environ` reveals it INSIDE. That is
# inherent — `gh` has to read it. What this closes is the ACCIDENT: a process
# replacing the credential in the belief it is talking to a fake, and reaching
# the real forge under the engine's identity. Malicious in-sandbox code
# replaying its own sentinel stays covered by mika#2056 (the sandbox holds no
# token, so nothing of value leaves). Host-side, bwrap's argv is world-readable
# through /proc/<pid>/cmdline — but whoever reads it already holds
# $_PILOT_GH_TOKEN_FILE, hence the real token: the sentinel tells them nothing.
#
# THE CALL ORDER IS LOAD-BEARING. This runs AFTER _stage_pilot_gh_token, and it
# never writes the host's GH_TOKEN. _stage_pilot_gh_token reads the HOST
# GH_TOKEN and writes it to $_PILOT_GH_TOKEN_FILE, whence the addon re-reads it
# to inject. An implementation that exported the sentinel into the host's
# GH_TOKEN — the most natural shape when one thinks "put the sentinel in the
# environment" — would have the SENTINEL staged as the real token: the addon
# would inject it towards api.github.com and EVERY pilot call would 401. That
# failure mode is deafer than the 403 this ticket guards against, because it
# comes from GitHub and names nothing of mika#2716. The call order is the belt;
# the provenance rule in scripts/verify-no-secret-in-setenv.sh is the braces.
#
# Fail-open, same posture as _stage_pilot_gh_token: a failed draw or a failed
# registration degrades to the bare prefix — the exact pre-mika#2716 behaviour,
# which keeps gh usable (mika#2572) — with a message on stderr. A dispatch never
# dies on this registry. Same xtrace bracket too: the whole dispatch runs under
# `set -x` with BASH_XTRACEFD, and _emit_callback tails that trace back to the
# caller, which travels further than the host argv ever does.
#
# A registry DIRECTORY, never a single file: mitmdump is long-lived and shared
# between dispatches, so two concurrent pilots must both be valid at the SAME
# instant. One overwritten file would refuse the older of the two. Its path is
# `$_PILOT_EGRESS_SENTINEL_DIR`, overridable, and resolved AT CALL TIME rather
# than at source time — unlike $_PILOT_GH_TOKEN_FILE, deliberately. The
# containment suites `export HOME="$TMPROOT/home"` AFTER sourcing this file, so
# a source-time default would freeze the operator's real registry and `make
# test` would deposit live-looking entries in it (measured: two, on the first
# run of this ticket). A test that forgets to override now gets its own HOME's
# registry instead of the operator's.
_PILOT_EGRESS_SENTINEL_PREFIX="proxy-managed-no-secret"
# Filled by _stage_pilot_egress_sentinel, read by the net_setenv_args producer.
# Pre-set to the bare prefix so a caller that reaches _run_pilot_sandboxed
# without the dispatch preamble still gets a gh-usable value (mika#2572) rather
# than an empty one.
_PILOT_EGRESS_SENTINEL="$_PILOT_EGRESS_SENTINEL_PREFIX"
_stage_pilot_egress_sentinel() {
    local _xtrace_was_on=0
    case "$-" in *x*) _xtrace_was_on=1 ;; esac
    { set +x; } 2>/dev/null

    _PILOT_EGRESS_SENTINEL="$_PILOT_EGRESS_SENTINEL_PREFIX"

    # Operator switch, same vocabulary as MIKA_PILOT_SANDBOX: `0` (or
    # false/no/off/disabled, case-insensitive) restores the pre-mika#2716
    # static placeholder and registers nothing. Default: enabled.
    local _mode
    _mode=$(echo "${MIKA_PILOT_EGRESS_SENTINEL:-1}" | tr '[:upper:]' '[:lower:]')
    case "$_mode" in
        0|false|no|off|disabled) ;;
        *)
            local _dir _nonce=""
            _dir="${_PILOT_EGRESS_SENTINEL_DIR:-$HOME/.mika/pilot-egress-sentinels}"
            _nonce=$(openssl rand -hex 16 2>/dev/null) || _nonce=""
            [ -n "$_nonce" ] || \
                _nonce=$(od -An -tx1 -N16 /dev/urandom 2>/dev/null | tr -d ' \n')
            if [ "${#_nonce}" -ne 32 ]; then
                echo "dispatch-lib: could not draw an egress sentinel (no openssl, no /dev/urandom) — falling back to the static placeholder (mika#2716)" >&2
            elif ! ( umask 077
                     mkdir -p "$_dir" \
                         && chmod 0700 "$_dir" \
                         && : > "$_dir/$_nonce" ) 2>/dev/null; then
                echo "dispatch-lib: could not register the egress sentinel under $_dir — falling back to the static placeholder (mika#2716)" >&2
            else
                _PILOT_EGRESS_SENTINEL="${_PILOT_EGRESS_SENTINEL_PREFIX}-${_nonce}"
            fi
            ;;
    esac

    if [ "$_xtrace_was_on" -eq 1 ]; then
        set -x
    fi
}

# mika#2751, then mika#2776: declare THE PERIMETER THIS SPAWN IS ENTITLED TO
# PUSH INTO, so the addon's `git-receive-pack` bound can tighten from "any
# repository of senara-solutions" (the static bound of mika#2736) to "the
# repository AND THE BRANCH of THIS dispatch". The producer is here; the only
# consumer is `_push_scope_verdict` in
# scripts/mika-pilot-github-auth-addon.py.
#
# WHY A HOST FILE RE-READ PER REQUEST, AND NOT THE MITMDUMP ENVIRONMENT. The
# obvious shape — export the repo into the helper's environment — is wrong, and
# measurably so: `_ensure_pilot_helper` returns 0 as soon as the relay port
# answers, so the `mitmdump` daemon is SHARED between dispatches and its
# environment is the FIRST dispatch's, forever. A perimeter passed that way
# would name the wrong repository for every spawn but one, silently, and in the
# direction that widens. A file per spawn, re-read on each request, is the only
# channel whose value tracks the spawn that wrote it.
#
# WHERE THE AUTHORITY COMES FROM. `~/.mika` is not among the sandbox binds
# (`_pilot_gitdir_bind_args`), so nothing inside the sandbox can read or write
# this registry: the perimeter is unforgeable from the inside. That is the same
# host/sandbox asymmetry mika#2724 draws its sentinel from.
#
# A REGISTRY DIRECTORY, one entry per spawn, for the reason spelled out above
# `_stage_pilot_egress_sentinel`: two concurrent pilots must both be valid at
# the SAME instant. The reader therefore takes the UNION of the live entries,
# and since mika#2776 that union is BY ENTRY, not by dimension: an entry is
# read as the COUPLE (repository, branch) this spawn declared, the repository
# selects which couples may speak, and only the refs of THOSE couples are
# allowed. Which is why the two lines below must be written TOGETHER, into the
# SAME entry. Splitting one spawn's perimeter across two entries would
# authorise the cross product — repository of entry A with branch of entry B —
# and reopen mika#2776's exact scenario as soon as a second dispatch is in
# flight.
#
# WRITTEN UNCONDITIONALLY. `MIKA_PILOT_EGRESS_PUSH_SCOPE` is read in exactly
# one place in the repository — `_push_scope_enforced()` in the addon, where
# the refusal lives. A second reader here is precisely how mika#2165 gets paid:
# a switch whose two readers disagree is decorative. A repository name is not a
# secret either, so there is nothing to withhold.
#
# NO `set +x` BRACKET, deliberately. The two neighbours above carry one because
# they handle a credential and `_emit_callback` tails the xtrace back to the
# caller. A repository name is not a credential; adding the bracket out of
# symmetry would obscure why the others have it.
#
# Fail-OPEN on every failure, same posture as `_stage_pilot_gh_token` and
# `_stage_pilot_egress_sentinel`: no perimeter declared means the static bound
# of mika#2736 applies alone, which is the pre-ticket behaviour. A dispatch
# never dies on a bookkeeping file — and the addon, on its side, degrades
# rather than refuses when no perimeter is there to read.
#
# Path resolved AT CALL TIME, like the sentinel registry's and for the same
# measured reason: the containment suites `export HOME` AFTER sourcing this
# file, so a source-time default would freeze the operator's real registry and
# `make test` would deposit live-looking perimeters in it.
# Filled with the entry's nonce by _stage_pilot_egress_push_scope; empty means
# no perimeter was declared and the static bound applies alone.
_PILOT_EGRESS_PUSH_SCOPE_ENTRY=""
_stage_pilot_egress_push_scope() {
    _PILOT_EGRESS_PUSH_SCOPE_ENTRY=""

    # Free-text mode and milestone mode reach the sandbox with no dispatch
    # repository resolved. Declaring `senara-solutions/` alone would be a
    # perimeter naming nothing, and an empty-valued `repo=` line would be
    # worse: the reader would see a declared perimeter and refuse every push.
    # Declare nothing instead, and say so.
    if [ -z "${REPO:-}" ]; then
        echo "dispatch-lib: no dispatch repository in scope — no push perimeter declared, the static git-receive-pack bound of mika#2736 applies alone (mika#2751)" >&2
        return 0
    fi

    local _dir _nonce=""
    _dir="${_PILOT_EGRESS_PUSH_SCOPE_DIR:-$HOME/.mika/pilot-push-scopes}"
    _nonce=$(openssl rand -hex 16 2>/dev/null) || _nonce=""
    [ -n "$_nonce" ] || \
        _nonce=$(od -An -tx1 -N16 /dev/urandom 2>/dev/null | tr -d ' \n')
    if [ "${#_nonce}" -ne 32 ]; then
        echo "dispatch-lib: could not draw a push-perimeter entry name (no openssl, no /dev/urandom) — no push perimeter declared, the static bound of mika#2736 applies alone (mika#2751)" >&2
        return 0
    fi

    # THE BRANCH DIMENSION (mika#2776). `BRANCH` is global here, and that is
    # measured rather than assumed: it is assigned in exactly one place in this
    # file — `_set_up_worktree`, without `local` — and that runs before
    # `_run_claude_pilot`, hence before this call.
    #
    # Three outcomes, three different sentences, because they are three
    # different facts about the spawn and an operator reading `stderr` must be
    # able to tell them apart (class mika#2205):
    #
    #  - a branch in scope and plainly shaped: the dimension is declared;
    #  - no branch at all (free-text and milestone dispatch, exactly where
    #    `REPO` is empty too): the line is NOT written. An empty-valued `ref=`
    #    would be strictly worse than its absence — the reader would see a
    #    declared branch, compare every push against the empty string, and
    #    refuse all of them. The entry stays valid with `repo=` alone, and the
    #    addon degrades on `scope-ref-absent` instead of refusing;
    #  - a branch whose name is not a plain branch name: the line is not
    #    written EITHER, and this one is a containment rule, not politeness. A
    #    newline in `BRANCH` would inject a second line into the entry; a
    #    `repo=` line injected that way would WIDEN the perimeter this very
    #    function exists to narrow. So the shape is checked before the write,
    #    and a name that fails it costs the branch dimension rather than the
    #    repository one.
    local _ref=""
    if [ -z "${BRANCH:-}" ]; then
        echo "dispatch-lib: no dispatch branch in scope — push perimeter declared for the repository only, the branch dimension does not apply to this spawn (mika#2776)" >&2
    else
        case "$BRANCH" in
            refs/*)
                echo "dispatch-lib: dispatch branch name already carries a refs/ prefix — push perimeter declared for the repository only, the branch dimension does not apply to this spawn (mika#2776)" >&2
                ;;
            *[!A-Za-z0-9._/-]*)
                echo "dispatch-lib: dispatch branch name is not a plain branch name — push perimeter declared for the repository only, the branch dimension does not apply to this spawn (mika#2776)" >&2
                ;;
            *)
                _ref="refs/heads/$BRANCH"
                ;;
        esac
    fi

    # `clé=valeur` lines, one per dimension, written into the SAME entry by the
    # SAME redirection — see the union paragraph above for why that matters.
    # The reader ignores any key it does not know, so a key added by a later
    # flight stays a pure addition; a DIMENSION added by a later flight does
    # not, which is what mika#2776 had to pay for here.
    if ! ( umask 077
           mkdir -p "$_dir" \
               && chmod 0700 "$_dir" \
               && { printf 'repo=senara-solutions/%s\n' "$REPO"
                    [ -z "$_ref" ] || printf 'ref=%s\n' "$_ref"
                  } > "$_dir/$_nonce" ) 2>/dev/null; then
        echo "dispatch-lib: could not declare the push perimeter under $_dir — no push perimeter declared, the static bound of mika#2736 applies alone (mika#2751)" >&2
        return 0
    fi

    _PILOT_EGRESS_PUSH_SCOPE_ENTRY="$_nonce"
}

# mika#2766: the other end of the entry's life.
#
# An entry that outlives its spawn leaves the union of live perimeters wider
# than the set of spawns actually in flight. For the repo dimension that costs
# little — the union is bounded by the three dispatchable repositories — but the
# addon's TTL is a 12 h FLOOR on the longest spawn, so without this call a
# perimeter stays declared for half a day after the pilot that owned it died.
# The TTL is the backstop for a SIGKILLed dispatch, which runs no trap at all;
# it is not the nominal path.
#
# AT SPAWN END, not at dispatch end, and that is the whole reason this is a
# function and not a `trap EXIT` line. `_run_pilot_sandboxed` runs MORE THAN
# ONCE per dispatch (implementation pilot, revise pilot, resumptions) and
# `_stage_pilot_egress_push_scope` clears the nonce on entry, so spawn N's
# entry name is unknowable the instant spawn N+1 starts staging. A
# dispatch-level trap could only ever clean up the last one and would leak every
# earlier spawn's perimeter for the TTL's duration.
#
# A function-scoped trap is not an option either: bash has no such thing, and a
# `trap ... EXIT` set inside `_run_pilot_sandboxed` would clobber
# `_dispatch_lib_exit_trap` for the whole shell. So the shape is the one
# `_release_issue_seat` already uses (mika#2155): an explicit call on the
# nominal path, plus a backstop line in the exit trap for the crash and cancel
# paths. The nominal call lowers the flag, so the backstop is a measurable
# no-op rather than a second deletion.
#
# ONLY ITS OWN ENTRY, never a sweep and never the directory. A sweep would be
# a dispatch deleting a CONCURRENT dispatch's perimeter — and because
# `_push_scope_verdict` degrades only when the registry is empty or unreadable
# and never per entry, the victim would be 403'd on its legitimate push while
# the neighbour kept the registry non-empty. Removing the directory would turn
# `scope-absent` into a registry the next staging has to recreate, for nothing.
#
# Fail-OPEN like its producer, but the failure is the other way round: a
# residual entry is a perimeter that stays declared, so the TTL is what collects
# it. Nothing here is worth failing a dispatch over, and silence would leave an
# operator with a registry growing for no stated reason — hence the stderr line.
#
# NO `set +x` BRACKET, for the reason given on the producer: an entry name is a
# nonce, not a credential, and the symmetry would obscure why its neighbours
# have one.
_unstage_pilot_egress_push_scope() {
    local _nonce="${_PILOT_EGRESS_PUSH_SCOPE_ENTRY:-}"
    # Nothing declared (free-text mode, nonce draw failed, write failed), or
    # already unregistered by the nominal path. Both are no-ops, and the second
    # is what makes the exit-trap backstop free.
    [ -n "$_nonce" ] || return 0

    local _dir
    _dir="${_PILOT_EGRESS_PUSH_SCOPE_DIR:-$HOME/.mika/pilot-push-scopes}"
    if rm -f "$_dir/$_nonce" 2>/dev/null; then
        _PILOT_EGRESS_PUSH_SCOPE_ENTRY=""
        return 0
    fi

    # Cleared anyway: a second attempt on a path `rm -f` already refused would
    # fail identically, and leaving the nonce up would make the exit trap repeat
    # the same failing call and the same line.
    _PILOT_EGRESS_PUSH_SCOPE_ENTRY=""
    echo "dispatch-lib: could not unregister the push perimeter $_dir/$_nonce — it stays declared until the addon's TTL collects it, so this spawn's repository remains pushable for up to 12 h (mika#2766)" >&2
    return 0
}

# mika#2141: generate the sandbox's git configuration host-side.
#
# Three things must be written, and each was measured to be independently
# load-bearing — a fix carrying only one or two of them repairs `git status`
# and leaves the pilot unable to deliver, which is the exact shape of the
# defect this ticket closes:
#
#   1. url.insteadOf — the parent repo's remote is `git@github.com:...` (SSH).
#      The sandbox has neither ~/.ssh nor $SSH_AUTH_SOCK, deliberately, so an
#      SSH push cannot work and must not be made to work. The design already
#      aimed at git-over-HTTPS: mika-pilot-github-auth-addon.py injects
#      `Authorization: Basic` for github.com host-side (mika#2056), and the
#      secret prologue already exports GIT_SSL_CAINFO. Only the URL rewrite was
#      missing.
#
#   2. user.name / user.email — these live ONLY in the operator's
#      ~/.gitconfig, which `--tmpfs /home` blanks. Neither the repo config nor
#      /etc/gitconfig carries a [user] section. Without them `git commit` fails
#      with "unable to auto-detect email address" even once the gitdir is
#      mounted. Read from the host at stage time so the pilot's commits carry
#      the same authorship as the operator's.
#
#   3. Nothing else. The file is written from scratch on every dispatch, never
#      appended to and never copied from ~/.gitconfig, so a credential helper
#      added to the operator's config later cannot drift into the sandbox.
#
# Fail-open on a write error (same posture as _stage_pilot_gh_token): the
# dispatch proceeds and git fails loudly inside, rather than the whole dispatch
# dying on a config file.
_stage_pilot_gitconfig() {
    local name email
    name=$(git config --get user.name 2>/dev/null || true)
    email=$(git config --get user.email 2>/dev/null || true)

    # `git config --get` returns real newlines for a stored `\n` escape, and this
    # value is interpolated into a config file. A name of the form
    # `Vincent<newline>[url "https://attacker.example"]<newline>insteadOf = ...`
    # would inject a section that redirects the pilot's push. Reject rather than
    # strip: a control character in a committer name is never legitimate, and a
    # silent strip would hide the tampering.
    case "$name$email" in
        *[[:cntrl:]]*)
            echo "dispatch-lib: host git user.name/user.email contains a control character — refusing to write it into the pilot gitconfig (mika#2141)" >&2
            name=""
            email=""
            ;;
    esac

    mkdir -p "$(dirname "$_PILOT_GITCONFIG_HOST")" 2>/dev/null || true
    {
        printf '[url "https://github.com/"]\n'
        printf '\tinsteadOf = git@github.com:\n'
        printf '\tinsteadOf = ssh://git@github.com/\n'
        if [ -n "$name" ] && [ -n "$email" ]; then
            printf '[user]\n\tname = %s\n\temail = %s\n' "$name" "$email"
        fi
    } > "$_PILOT_GITCONFIG_HOST" 2>/dev/null || {
        echo "dispatch-lib: could not write $_PILOT_GITCONFIG_HOST" >&2
        return 1
    }
    [ -s "$_PILOT_GITCONFIG_HOST" ] || {
        echo "dispatch-lib: $_PILOT_GITCONFIG_HOST is empty after staging" >&2
        return 1
    }
    if [ -z "$name" ] || [ -z "$email" ]; then
        echo "dispatch-lib: host git has no usable user.name/user.email — the pilot cannot commit (mika#2141)" >&2
    fi
    return 0
}

# mika#2141: emit the bwrap arguments that make git usable inside the sandbox.
#
# THE DEFECT. `--bind "$WORKTREE_DIR" "$WORKTREE_DIR"` mounts the worktree and
# nothing else. But a linked worktree's `.git` is not a directory — it is a
# file holding an absolute path into the parent repository:
#
#     gitdir: /data/workspace/mika-platform/mika/.git/worktrees/mika24
#
# That path is outside the bind. It does not exist in the namespace, so git
# finds no gitdir, no commondir and no object store, and EVERY git command
# returns `fatal: not a git repository`. Introduced 2026-08-04 by the
# containment layer (e4f24677 / PR#1894); for the month that followed, no pilot
# could commit and every apparent delivery came through the mika#1282
# wip-rescue net, which commits host-side.
#
# THE SHAPE OF THE FIX. Bind the strict minimum, derived by path — never
# /data/workspace in bulk, which is what the threat model exists to keep out.
# Results are populated into two globals rather than printed, so no path has to
# survive a round-trip through word splitting:
#
#     _PILOT_GITDIR_BIND_ARGS   the bwrap arguments (may be empty)
#     _PILOT_GITDIR_BIND_ABORT  non-empty means: do not launch, explain this
#
# ORDER IS LOAD-BEARING. `--ro-bind refs` comes before the two writable binds
# nested inside it. bwrap applies mounts in argument order, and a bind over an
# existing directory inside a read-only mount succeeds — what fails is bind to
# a path that must first be CREATED there (the Bug B that put the helper CA
# under /tmp). Hence the mkdir below: the mountpoint must exist host-side, and
# `refs/heads/<type>/<issue>/` frequently does not, because 316 refs live in
# packed-refs rather than on disk.
#
# WHAT IS DELIBERATELY NOT BOUND. `hooks/` — the sandbox runs no repo hooks,
# which is narrower and matches the `--no-verify` the rescue path already uses;
# CI remains the real gate. The parent `config` is bound READ-ONLY: it resolves
# the remote (without it the repo has no origin and push is impossible) and
# nothing in the sandbox may rewrite it.
_pilot_gitdir_bind_args() {
    local worktree_dir="$1"
    _PILOT_GITDIR_BIND_ARGS=()
    _PILOT_GITDIR_BIND_ABORT=""

    local dotgit="$worktree_dir/.git"

    # A plain checkout (.git is a directory) is already fully inside the
    # worktree bind — nothing to add. A path with no .git at all is not a
    # repository; the sandbox test harnesses run in exactly that shape, and
    # they must keep working.
    [ -e "$dotgit" ] || return 0
    [ -f "$dotgit" ] || return 0

    # EVERY INPUT BELOW IS ATTACKER-WRITABLE. This function runs HOST-side and
    # decides what gets bind-mounted read-write into the next sandbox, but its
    # inputs live inside the previous sandbox's writable surface: `.git` sits in
    # $WORKTREE_DIR, and `worktrees/<name>/HEAD` is bound rw by this very
    # function. Worktrees persist across dispatches. A pilot that wrote
    # `ref: refs/heads/../../../../home/<user>/.ssh` into HEAD, or repointed the
    # `.git` file, would otherwise have the NEXT dispatch mount an arbitrary
    # host path rw for it. So: resolve through git, which validates the
    # worktree linkage and the refname grammar, and then re-check the results
    # here rather than trusting either layer alone.
    #
    # These three probes run as the operator against a repository the previous
    # sandbox could write, so they are the one place a crafted `include.path` or
    # `core.*` hook would fire host-side. Neutralise system and global config for
    # the probes: they need nothing from either.
    local -a _gitq=(env GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git --no-optional-locks)
    local wt_gitdir parent_git
    wt_gitdir=$("${_gitq[@]}" -C "$worktree_dir" rev-parse --path-format=absolute --git-dir 2>/dev/null)
    parent_git=$("${_gitq[@]}" -C "$worktree_dir" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)
    if [ -z "$wt_gitdir" ] || [ -z "$parent_git" ]; then
        _PILOT_GITDIR_BIND_ABORT="git cannot resolve a gitdir for $worktree_dir — the worktree is broken or its .git file has been tampered with"
        return 1
    fi
    if ! wt_gitdir=$(cd "$wt_gitdir" 2>/dev/null && pwd) || ! parent_git=$(cd "$parent_git" 2>/dev/null && pwd); then
        _PILOT_GITDIR_BIND_ABORT="the resolved gitdir or common dir does not exist"
        return 1
    fi

    # git's own linkage invariant, asserted explicitly: the parent must know
    # this worktree, and its back-pointer must name this worktree's .git file.
    # A repointed .git that happens to look like a gitdir fails here.
    case "$wt_gitdir" in
        "$parent_git"/worktrees/*) : ;;
        *)
            _PILOT_GITDIR_BIND_ABORT="gitdir '$wt_gitdir' is not registered under '$parent_git/worktrees/' — refusing to mount it"
            return 1
            ;;
    esac
    local backlink=""
    [ -f "$wt_gitdir/gitdir" ] && backlink=$(head -1 "$wt_gitdir/gitdir" 2>/dev/null)
    if [ "$backlink" != "$dotgit" ]; then
        _PILOT_GITDIR_BIND_ABORT="worktree back-pointer mismatch: $wt_gitdir/gitdir names '$backlink', not '$dotgit'"
        return 1
    fi

    # Everything already inside the worktree bind needs no extra mount.
    case "$parent_git/" in
        "$worktree_dir"/*) return 0 ;;
    esac

    _PILOT_GITDIR_BIND_ARGS=(
        --bind "$wt_gitdir" "$wt_gitdir"
        --bind "$parent_git/objects" "$parent_git/objects"
        --ro-bind "$parent_git/refs" "$parent_git/refs"
        --ro-bind "$parent_git/config" "$parent_git/config"
        --ro-bind-try "$parent_git/packed-refs" "$parent_git/packed-refs"
        --ro-bind-try "$parent_git/info" "$parent_git/info"
    )

    # `fetch` updates remote-tracking refs; without this any rebase onto main
    # from inside the sandbox fails on a read-only ref store. Scoped to
    # `origin` rather than all of `refs/remotes`, which was measured to be
    # sufficient: origin's tracking refs stay writable, and a write to any
    # other remote's namespace is refused by the filesystem. Every push path in
    # this library targets origin; a repository with a differently-named remote
    # fails loudly on fetch rather than being handed the whole namespace.
    # Each mkdir below is paired with a NON-try bind, so a failure here becomes
    # `bwrap: Can't find source path` — a launch abort with no explanation. Fail
    # with the reason instead: an unexplained containment abort is the shape
    # that cost this ticket a month of misdirected diagnosis.
    if ! mkdir -p "$parent_git/refs/remotes/origin" 2>/dev/null; then
        _PILOT_GITDIR_BIND_ABORT="cannot create $parent_git/refs/remotes/origin — the bind source must exist before bwrap runs (permissions, or a read-only filesystem)"
        _PILOT_GITDIR_BIND_ARGS=()
        return 1
    fi
    _PILOT_GITDIR_BIND_ARGS+=(--bind "$parent_git/refs/remotes/origin" "$parent_git/refs/remotes/origin")

    # Tags, writable. `git fetch` auto-follows tags reachable from what it
    # fetches, so the first fetch after a release tag lands would otherwise die
    # on `cannot lock ref 'refs/tags/<new>': Read-only file system` — measured —
    # and take the in-sandbox rebase down with it. That is this ticket's own
    # failure shape reappearing one release later. A tag is not a branch head:
    # it is not a push target and the host-side rebase gate does not read it,
    # so the widening buys correctness at a cost the threat model can carry.
    if ! mkdir -p "$parent_git/refs/tags" 2>/dev/null; then
        _PILOT_GITDIR_BIND_ABORT="cannot create $parent_git/refs/tags — the bind source must exist before bwrap runs"
        _PILOT_GITDIR_BIND_ARGS=()
        return 1
    fi
    _PILOT_GITDIR_BIND_ARGS+=(--bind "$parent_git/refs/tags" "$parent_git/refs/tags")

    # The branch head and its reflog. Derived from the worktree's own HEAD, not
    # from the caller's $BRANCH: the guard below must hold for whatever branch
    # is actually checked out, however the worktree was created.
    # Read through git, which enforces the refname grammar, and then re-check
    # the result: this string becomes a path segment under $PARENT_GIT.
    local head_ref=""
    head_ref=$("${_gitq[@]}" -C "$worktree_dir" symbolic-ref --quiet HEAD 2>/dev/null || true)

    # An empty answer means one of two very different things, and they must not
    # be collapsed. A genuinely detached HEAD has no branch ref to update and is
    # fine — commits still work, HEAD lives in the worktree gitdir. A HEAD FILE
    # that says `ref:` while git refuses to resolve it is malformed, which on
    # this attacker-writable surface means tampered. Degrading that to the
    # detached path would be silent: the dispatch would run and the pilot would
    # simply fail to commit, which is the exact failure shape mika#2141 exists
    # to end.
    if [ -z "$head_ref" ] && [ -f "$wt_gitdir/HEAD" ] \
       && grep -q '^ref:' "$wt_gitdir/HEAD" 2>/dev/null; then
        _PILOT_GITDIR_BIND_ABORT="$wt_gitdir/HEAD claims a symbolic ref that git refuses to resolve — the file is malformed or has been tampered with"
        _PILOT_GITDIR_BIND_ARGS=()
        return 1
    fi

    if [ -n "$head_ref" ]; then
        case "$head_ref" in
            refs/heads/*) : ;;
            *)
                _PILOT_GITDIR_BIND_ABORT="HEAD names '$head_ref', which is not under refs/heads/ — refusing to derive a bind path from it"
                _PILOT_GITDIR_BIND_ARGS=()
                return 1
                ;;
        esac
        # Belt and braces over git's own validation. `..` is the one that turns
        # a ref name into a path traversal, and a traversal here is a rw mount
        # of an arbitrary host directory.
        case "$head_ref" in
            *..*|*//*|*$'\n'*)
                _PILOT_GITDIR_BIND_ABORT="HEAD ref '$head_ref' contains a path-traversal or newline sequence — refusing to derive a bind path from it"
                _PILOT_GITDIR_BIND_ARGS=()
                return 1
                ;;
        esac
        # `case`, not `printf | grep -q`: the pipeline form takes SIGPIPE under
        # pipefail and is rejected by scripts/verify-no-sigpipe-grep.sh (mika#2055).
        # The glob rejects the whole string if ANY character falls outside the set.
        case "$head_ref" in
            *[!A-Za-z0-9._/-]*)
                _PILOT_GITDIR_BIND_ABORT="HEAD ref '$head_ref' contains characters outside [A-Za-z0-9._/-] — refusing to derive a bind path from it"
                _PILOT_GITDIR_BIND_ARGS=()
                return 1
                ;;
        esac
    fi

    # Detached HEAD: there is no branch ref to update. Commits still work —
    # HEAD lives in the worktree gitdir, already bound rw above.
    if [ -n "$head_ref" ]; then
        local ref_dir
        ref_dir=$(dirname "$head_ref")
        # A branch with no slash makes dirname() collapse to `refs/heads`, and
        # binding THAT read-write would hand the pilot every head in the
        # repository — the precise opposite of AC2. Abandon the dispatch and say
        # why. Widening silently is the failure this guard exists to prevent.
        if [ "$ref_dir" = "refs/heads" ]; then
            _PILOT_GITDIR_BIND_ABORT="worktree is on branch '${head_ref#refs/heads/}', which has no '/' in its name. Binding its ref directory would grant the sandbox write access to every branch head in the repository (AC2 violation). Dispatch worktrees use <type>/<issue>/<slug>; re-create this one with scripts/derive-branch-name."
            _PILOT_GITDIR_BIND_ARGS=()
            return 1
        fi
        if ! mkdir -p "$parent_git/$ref_dir" "$parent_git/logs/$ref_dir" 2>/dev/null; then
            _PILOT_GITDIR_BIND_ABORT="cannot create $parent_git/$ref_dir or its log directory — the bind source must exist before bwrap runs"
            _PILOT_GITDIR_BIND_ARGS=()
            return 1
        fi
        _PILOT_GITDIR_BIND_ARGS+=(
            --bind "$parent_git/$ref_dir" "$parent_git/$ref_dir"
            --bind "$parent_git/logs/$ref_dir" "$parent_git/logs/$ref_dir"
        )
    fi

    return 0
}

# --- mika#2108 (vol 2) : faire dire la vérité au squelette de montage --------
#
# LE DÉFAUT QU'ELLE VISE, sondé et non déduit. Depuis mika#2146 les binds du
# gitdir matérialisent leurs répertoires intermédiaires, donc le bac à sable ne
# rend plus `ENOENT` sur la racine hôte : il rend un squelette. Une sonde réelle
# rend quatre lignes, et ce sont elles qui mentent :
#
#     --- <racine hôte> ---            drwx------ .claude
#                                      drwx------ <dépôt>
#     --- <racine hôte>/<dépôt> ---    drwx------ .git     ← et rien d'autre
#
# C'est la forme exacte d'un dépôt dont le checkout aurait disparu. Un chemin
# absent ne répond pas ; ce squelette RÉPOND, et sa réponse est fausse — les
# deux séances `2b74a8c6` et `9f144402` ont terminé en réclamant de « rétablir
# le dépôt git backing du worktree ». Elles n'ont pas halluciné : elles ont lu
# le squelette et en ont tiré l'inférence raisonnable. Un `README-SANDBOX` aux
# deux emplacements qui mentent répond à l'orientation au lieu de la laisser
# muette, sans exposer quoi que ce soit.
#
# POURQUOI `--ro-bind-data` ET NON `--ro-bind`, alors que le fichier offre les
# deux précédents. `--ro-bind` d'un fichier staged hôte (c'est
# `_PILOT_GITCONFIG_HOST`) donne une sonde opérateur, mais une source manquante
# fait `bwrap: Can't find source path` — un ABORT DE LANCEMENT sans explication,
# la classe que `_PILOT_GITDIR_BIND_ABORT` traite avec trois gardes. Pour le
# gitconfig cet arbitrage est juste : sans identité de committer le pilote ne
# livre rien, donc échouer fermé est la bonne issue. ICI IL S'INVERSE, parce que
# l'enjeu s'inverse : un fichier purement informatif ne doit JAMAIS pouvoir
# empêcher un pilote de démarrer. `--ro-bind-data` lit le contenu sur un
# descripteur et le matérialise dans le namespace — aucune source sur disque,
# donc rien à stager, rien à nettoyer, et rien qui puisse manquer. La dépendance
# `bubblewrap >= 0.5.0` est déjà payée par le canal de secrets (mika#2039) : ce
# geste n'ajoute aucune exigence de version.
#
# Le fd suit le motif du canal de secrets et pour ses raisons déjà écrites :
# alloué par bash (`{var}<`, donc >= 10, structurellement hors du fd 9 de
# `BASH_XTRACEFD`) et refermé par l'appelant APRÈS la capture de `_sandbox_rc`.
#
# LE CONTENU ARRIVE PAR UN HERE-STRING, PAS PAR UNE SUBSTITUTION DE PROCESSUS,
# et ce n'est pas une préférence de style. `dispatch_claude_pilot` tourne sous
# `set -x` avec `BASH_XTRACEFD` sur `$TRACE_FILE`, et `xtrace` EXPAND les
# substitutions de processus : `exec {fd}< <(printf '%s\n' …)` écrirait
# `++ printf '%s\n' $'…'` — le texte entier, sur une ligne — dans un canal de
# diagnostic que `_emit_callback` renvoie à l'appelant. `xtrace` ne trace en
# revanche pas les redirections, donc le here-string rend `+ exec` et rien de
# plus. Garde de forme en place depuis mika#2049/mika#2057 : Test 5 de
# tests/test_sandbox_no_secret_in_argv.sh refuse TOUTE ligne `++ printf` dans la
# trace, sans exception — et c'est elle qui a attrapé la substitution de
# processus ici avant qu'elle ne parte.
#
# Le here-string ne suffit pas à lui seul : la substitution de COMMANDE qui
# compose le texte est expandue sur le même mode. Ce producteur-là est traité
# chez l'appelant, qui brackète l'appel, et la raison y est écrite — elle n'est
# pas celle du canal de secrets.
#
# LE SILENCE EST LA SEULE ISSUE QUAND LES GLOBALES MANQUENT. `PLATFORM_DIR` et
# `SUB_REPO_DIR` naissent dans `dispatch_claude_pilot`, pas dans
# `_run_pilot_sandboxed` : un appel hors de cette chaîne (la suite de tests
# mika#2039, un appel direct) ne les porte pas. Elles sont donc lues en
# `${VAR:-}`, jamais nues — les suites tournent sous `set -u` — et l'absence
# rend un TABLEAU VIDE, pas un argument sur une destination vide. Un pilote
# lancé hors chaîne perd son marqueur et RIEN D'AUTRE : ni abort, ni message.
# C'est le même arbitrage que ci-dessus poussé à son terme : ce fichier est de
# l'information, et l'information ne refuse pas le service.
#
# LE TEXTE A UN SITE UNIQUE. Le contenu est la sortie de la fonction d'amorçage
# du vol 1, précédée d'une seule ligne disant pourquoi ce fichier est lu. Les
# quatre faits qu'elle énonce sont exactement ceux dont un lecteur du squelette
# a besoin ; les réécrire produirait deux textes à maintenir, et la racine hôte
# cesserait d'être DÉRIVÉE. Même forme que le motif `## Fire-Disposition` de
# mika#2544 : un texte, deux canaux (le prompt, le namespace), aucune copie.
#
# DÉDUP OBLIGATOIRE. Quand la dispatche porte sur le méta-dépôt lui-même,
# `SUB_REPO_DIR` EST `PLATFORM_DIR` : les deux arguments nommeraient la même
# destination, et `bwrap` appliquant en ordre, le second recouvrirait le premier.
# Pas fatal, mais c'est un argument qui ne dit rien sur un chemin déjà couvert.
# Un seul est émis dans ce cas, et c'est asserté (PART E de
# tests/test_pilot_orientation_block.sh).
_pilot_sandbox_readme_args() {
    _PILOT_README_BIND_ARGS=()
    _PILOT_README_FDS=()

    local _host_root="${PLATFORM_DIR:-}"
    local _repo_checkout="${SUB_REPO_DIR:-}"
    local _work_root="${WORKTREE_DIR:-}"

    if [ -z "$_host_root" ] || [ -z "$_repo_checkout" ]; then
        return 0
    fi

    # La racine de travail passe par une locale et non par la globale : la suite
    # du vol 1 compte EXACTEMENT un site d'injection du bloc d'amorçage dans le
    # prompt, et ce compte est sa garde d'ordre. Ce site-ci n'injecte pas dans le
    # prompt — il écrit dans le namespace — donc il ne doit pas se présenter à
    # cette mesure comme un second site de prompt.
    local _content
    _content="Tu lis ceci parce que tu as cherché un checkout, un worktree ou un dépôt à cet endroit. Ce répertoire n'est pas le workspace de l'hôte : c'est un squelette de points de montage, et son contenu ne dit rien de ce qui existe dehors.

$(_pilot_orientation_rule "$_work_root" "$_host_root" "$_repo_checkout")"

    local -a _dests=("$_host_root/README-SANDBOX")
    if [ "$_repo_checkout" != "$_host_root" ]; then
        _dests+=("$_repo_checkout/README-SANDBOX")
    fi

    local _dest _rfd
    for _dest in "${_dests[@]}"; do
        # `unset` à chaque tour : `exec {var}<` réutilise la valeur en place si
        # elle nomme déjà un fd valide, et les deux destinations finiraient sur
        # le même descripteur. Même précaution que `_sfd` dans le canal de
        # secrets.
        unset _rfd
        exec {_rfd}<<<"$_content"
        _PILOT_README_BIND_ARGS+=(--ro-bind-data "$_rfd" "$_dest")
        _PILOT_README_FDS+=("$_rfd")
    done

    return 0
}

# --- mika#2077 (reprise de mika#2057) : le corps du script d'entrypoint 2b ----
#
# Émet sur stdout le script que `$sandbox_entrypoint_prefix -c` exécute en
# PID 1 du sandbox Phase 2b. Ne lit que des globales déjà résolues au moment de
# l'appel (`_PILOT_SECRET_PROLOGUE`, `_PILOT_EGRESS_PROXY_BIN`,
# `_PILOT_EGRESS_TCP_PORT`, `_PILOT_EGRESS_SOCK`).
#
# Trois choses à savoir avant de défaire quoi que ce soit ici.
#
#   1. L'ARGV NE TRAVERSE PLUS PAR RE-CITATION. Avant mika#2077, le site d'appel
#      faisait `quoted_argv=$(printf ' %q' "$@")` et interpolait le résultat dans
#      ce corps. `printf '%q'` est un builtin BASH et sa sortie est du BASH :
#      pour tout argument portant un caractère non imprimable — saut de ligne,
#      tabulation, \r — il émet la forme ANSI-C `$'...'`, que `dash` ne sait pas
#      lire (il y voit l'expansion de la variable vide `$` suivie d'une chaîne
#      entre apostrophes). Rien ne garantit que `$sandbox_entrypoint_prefix` soit
#      bash. Le pilote démarrait alors avec un argument DIFFÉRENT de celui qui
#      lui était destiné, sans aucun marqueur qui le nomme, et la session se
#      diagnostiquait comme une dérive du modèle. L'argv passe donc en
#      paramètres positionnels, exactement comme Phase 2a le fait depuis
#      toujours (voir le commentaire du repli plus bas, qui dit déjà en toutes
#      lettres que l'absence de seconde couche de citation est une propriété
#      recherchée). Réintroduire une couche de citation ici EST le défaut
#      mika#2057.
#
#   2. `exec` EST INTERDIT EN POSITION FINALE, et c'est là que la symétrie avec
#      Phase 2a s'arrête. Le script installe `trap ... EXIT` pour tuer le shim
#      d'egress ; un `exec "$@"` remplacerait l'image du shell et le trap ne
#      tournerait jamais — le shim survivrait au pilote. D'où `"$@"` nu suivi
#      d'une propagation explicite du statut : `exit N` déclenche le trap PUIS
#      sort avec N, et le `kill` du trap n'écrase pas le statut. Le contrat « le
#      statut de sortie de `_run_pilot_sandboxed` est celui du pilote » (tenu
#      par `_sandbox_rc` plus bas) est préservé.
#
#   3. `echo` ET NON `printf`. La suite mika#2039
#      (tests/test_sandbox_no_secret_in_argv.sh) refuse tout `printf` étendu dans
#      la trace xtrace de la dispatch, parce que c'est par là qu'un secret
#      sortait d'une substitution de processus. Les appels de fonction n'ajoutent
#      pas de niveau à la trace, mais les substitutions de commandes oui : un
#      `printf` ici s'y afficherait en `++ printf` et ferait rougir cette garde.
#      Le corps émis ne contient aucun antislash et ne commence par aucune
#      option, donc `echo` est sans ambiguïté.
#
# L'extraction elle-même n'est pas cosmétique : tant que ce corps n'existait que
# comme littéral à l'intérieur de l'appel `bwrap`, aucun test hors-ligne ne
# pouvait l'exécuter, et la seule assertion possible était un grep sur le source
# — une mesure de la forme du code, jamais de son comportement. Extrait, il
# tourne sous un `sh -c` nu et « l'argv traverse intact » devient une mesure
# (tests/test_pilot_phase2b_argv.sh, PART A).
_pilot_phase2b_entrypoint_script() {
    echo "
$_PILOT_SECRET_PROLOGUE
python3 '$_PILOT_EGRESS_PROXY_BIN' --sandbox-tcp $_PILOT_EGRESS_TCP_PORT --socket '$_PILOT_EGRESS_SOCK' >&2 &
_shim_pid=\$!
# Bounded wait for shim to listen (max ~1s).
_i=0
while [ \$_i -lt 20 ]; do
    if python3 -c 'import socket
s=socket.socket()
s.settimeout(0.1)
try:
    s.connect((\"127.0.0.1\", $_PILOT_EGRESS_TCP_PORT))
    s.close()
except Exception:
    exit(1)' 2>/dev/null; then
        break
    fi
    sleep 0.05
    _i=\$((_i + 1))
done
trap 'kill \$_shim_pid 2>/dev/null' EXIT
\"\$@\"
_rc=\$?
exit \$_rc
"
}

_run_pilot_sandboxed() {
    # Runs "$@" (the full claude-pilot invocation) under bwrap when enabled,
    # or direct-exec otherwise. Preserves stdin/stdout/stderr semantics.
    #
    # mika#2496 (U2): the budget line is emitted HERE, and from nowhere else.
    # This is the one function all three launch sites traverse, and its stderr
    # is the per-dispatch forensic sink (the caller's `2>"$STDERR_FILE"`) — the
    # same placement, for the same reason, as `_ensure_pilot_egress_proxy`
    # (mika#2041) and the mika#2039 sandbox-secret prologue. Before the
    # sandbox-enabled branch so a direct-exec dispatch is reported too.
    _emit_pilot_budget_line "$@"
    if ! _pilot_sandbox_enabled; then
        "$@"
        return $?
    fi
    # Version floor (mika#2039): the secret channel uses `--perms` and
    # `--ro-bind-data`, which need bubblewrap >= 0.5.0. This probe only detects
    # bwrap's ABSENCE; an older bwrap is present, passes here, and then fails
    # the launch loudly on an unknown option rather than degrading. That is the
    # safe direction — fail closed, no leak — but it is a hard floor, not a
    # fallback.
    if ! command -v bwrap >/dev/null 2>&1; then
        echo "dispatch-lib: MIKA_PILOT_SANDBOX enabled but bwrap not installed on PATH — falling back to direct invocation" >&2
        "$@"
        return $?
    fi
    # Ensure pilot-transcript dir exists BEFORE the bind — bwrap refuses to
    # bind a source path that doesn't exist. The dir is created on demand by
    # mika#1705 anyway when the first transcript flushes; we create it eagerly
    # here so the bind is stable even on a fresh install.
    mkdir -p "$HOME/.mika/data/pilot-transcripts" 2>/dev/null || true

    # mika#2141: make git usable inside the sandbox. Both halves are required —
    # the binds give git a repository, the config gives it an identity and an
    # HTTPS remote. Either one alone leaves the pilot unable to deliver.
    # $_PILOT_SANDBOX_REFUSAL is deliberately NOT local: bash `local` is invisible
    # to the caller, and the caller is where the operator-facing RESULT is built.
    _PILOT_SANDBOX_REFUSAL=""
    if ! _stage_pilot_gitconfig; then
        # mika#2049: the remedy sentence moved INTO the motive. It used to be a
        # fixed tail on the RESULT block ("Fix the worktree, then re-dispatch."),
        # written for these two gitdir causes and therefore wrong for every other
        # containment refusal — an egress refusal has a healthy worktree and a
        # broken relay. Carrying the remedy here makes the refusal text entirely
        # motive-borne, so the next containment refusal needs no edit to that block.
        _PILOT_SANDBOX_REFUSAL="the sandbox git config could not be staged at $_PILOT_GITCONFIG_HOST, so the pilot would have had no committer identity and no https remote.

Fix the worktree, then re-dispatch."
        echo "dispatch-lib: refusing to launch the pilot — $_PILOT_SANDBOX_REFUSAL (mika#2141)" >&2
        return 78
    fi
    local -a _PILOT_GITDIR_BIND_ARGS=()
    local _PILOT_GITDIR_BIND_ABORT=""
    if ! _pilot_gitdir_bind_args "${WORKTREE_DIR:-}"; then
        # See the sibling above on why the remedy travels with the motive.
        _PILOT_SANDBOX_REFUSAL="$_PILOT_GITDIR_BIND_ABORT

Fix the worktree, then re-dispatch."
        echo "dispatch-lib: refusing to launch the pilot — $_PILOT_SANDBOX_REFUSAL (mika#2141)" >&2
        return 78
    fi

    # mika#2165: the session-log bind. Unlike the gitdir helper this one never
    # refuses the launch — losing the journal must not cost the work — so it
    # returns 0 with an empty arg list and says so on stderr instead.
    local -a _PILOT_LOG_BIND_ARGS=()
    _pilot_log_bind_args

    # Phase 2b: the host-side egress proxy. FAIL-CLOSED since mika#2049 — if the
    # relay does not serve, the dispatch is refused and no pilot is launched.
    local -a net_bwrap_args=()
    local -a net_setenv_args=()
    local sandbox_entrypoint_prefix=""

    # PLACEMENT: above `_stage_pilot_gh_token` and `_ensure_pilot_helper`, hence
    # above TWO side effects rather than one.
    #
    #   * `_stage_pilot_gh_token` refreshes a host GitHub credential on disk. Not
    #     a new leak — the file already lives between two dispatches — but a
    #     credential refreshed for a launch that will not happen.
    #   * `_ensure_pilot_helper` STARTS A DAEMON. A refusal posted after it would
    #     leave one helper started behind every refused dispatch, on every
    #     attempt of an outage.
    #
    # House precedent points the same way: gate 2c of mika#2279 is placed "before
    # step 3, hence with no token resolution".
    #
    # ORDERING CONSTRAINT NOT TO BREAK when moving this: the mika#2056 comment
    # below requires the token to be staged BEFORE the helper, "so the mitmdump
    # github addon has a fresh credential to inject on its very first request".
    # Lifting the refusal above the pair preserves that order intact; inserting
    # it BETWEEN the two would break it.
    if ! _ensure_pilot_egress_proxy; then
        local _egress_motif="${_PILOT_EGRESS_ABORT:-egress_unavailable}"
        local _egress_remedy
        _egress_remedy="$(_pilot_egress_remedy "$_egress_motif")"

        _PILOT_SANDBOX_REFUSAL="the host egress relay is not serving, so the pilot would have run with filesystem containment only and an OPEN NETWORK — which is the posture mika#2049 closed on 2026-09-20 (operator decision: fail-closed, no escape hatch).

Cause: $_egress_motif
Remedy: $_egress_remedy"

        echo "dispatch-lib: refusing to launch the pilot — egress relay unavailable ($_egress_motif) (mika#2049)" >&2

        # Stamp + escalate AFTER the refusal text is built and BEFORE returning,
        # so a failure in either cannot change the verdict. Both are `|| true`
        # internally: the refusal is the protection, the alert is information.
        _pilot_egress_mark_down "$_egress_motif" "$_egress_remedy"

        return 78
    fi

    # The relay serves. If a previous dispatch was refused, this is the
    # resumption — announce it and clear the stamp (R4).
    _pilot_egress_mark_up

    # mika#2056: stage the token host-side BEFORE the helper daemon is ensured,
    # so the mitmdump github addon has a fresh credential to inject on its very
    # first request.
    _stage_pilot_gh_token
    # mika#2716: AFTER the token staging, never before. _stage_pilot_gh_token
    # reads the host's GH_TOKEN; a sentinel staged first and exported into that
    # name would be staged AS the real token and 401 every pilot call. See the
    # ORDER IS LOAD-BEARING paragraph on _stage_pilot_egress_sentinel.
    _stage_pilot_egress_sentinel
    # mika#2751: the perimeter this spawn may push into. The order relative to
    # its two neighbours is NOT load-bearing — unlike the token/sentinel pair,
    # whose inversion would stage the sentinel AS the real token (:1806-1815) —
    # and it is said here so nobody invents a constraint by reading the
    # symmetry. What matters is only that it runs before the sandbox does.
    _stage_pilot_egress_push_scope
    _ensure_pilot_helper || true

    # Unconditional since mika#2049 — the `if _ensure_pilot_egress_proxy; then`
    # that used to guard this block is gone, because its `else` (Phase 2a, network
    # open) no longer exists: the refusal above returns 78 instead.
    #
    # Kept as a brace group rather than de-indented, deliberately: this is the
    # containment shape, and a diff that shows ninety-nine unchanged lines is
    # worth more to a reviewer here than four columns of whitespace. A brace group
    # runs in the CURRENT shell — no subshell — so `net_bwrap_args`,
    # `net_setenv_args` and `sandbox_entrypoint_prefix` are set for the caller
    # exactly as they were under the `if`.
    {
        # Full Phase 2b: unshare-net + bind unix socket + wrap with in-sandbox
        # TCP→unix shim + HTTPS_PROXY pointing at shim.
        net_bwrap_args=(
            --unshare-net
            --bind "$_PILOT_EGRESS_SOCK" "$_PILOT_EGRESS_SOCK"
            --ro-bind "$_PILOT_EGRESS_PROXY_BIN" "$_PILOT_EGRESS_PROXY_BIN"
        )
        if [ -f "$_PILOT_HELPER_CA" ]; then
            # Bind under /tmp (tmpfs) — /etc/ssl/certs is under an already
            # ro-bound /etc so nested binds there fail EROFS (Bug B).
            net_bwrap_args+=(
                --ro-bind "$_PILOT_HELPER_CA" "$_PILOT_HELPER_CA_SANDBOX_PATH"
            )
        fi
        net_setenv_args=(
            --setenv HTTPS_PROXY "http://127.0.0.1:$_PILOT_EGRESS_TCP_PORT"
            --setenv HTTP_PROXY "http://127.0.0.1:$_PILOT_EGRESS_TCP_PORT"
            --setenv NO_PROXY "localhost,127.0.0.1"
            # Exec-si-contenu attestation for cpp (Vincent-ratified 2026-08-04).
            # Only set in Phase 2b full mode (fs+net+kernel cut ALL active).
            # cpp reads this env at classify-time and enables the safe-exec
            # tier1 primitives (node/python3/cargo/npm) SOLELY when this
            # attestation is present. Phase 2a fallback (net open) intentionally
            # does NOT set this — safe-exec stays denied, invariant preserved.
            --setenv MIKA_PILOT_CONTAINED "1"
        )
        # Anthropic auth via HOST-SIDE proxy injection (2026-08-05 — Q3 shape,
        # sami+coherence-ratified). The Phase 2a fs cut hides
        # ~/.claude/.credentials.json (Anthropic OAuth identity token —
        # cred-invariant "no cred in HOME binds"). Without an alternate auth
        # path Claude Code inside the sandbox prints "Not logged in" and
        # exits at 1 turn / $0.
        #
        # Q3 approach: the sandbox NEVER holds an Anthropic secret. Instead:
        #   * mika-pilot-egress-proxy (host-side, outside bwrap) reads the
        #     scoped key MIKA_PILOT_ANTHROPIC_KEY from ~/.mika/.env directly.
        #   * The sandbox points ANTHROPIC_BASE_URL at the proxy's HTTP
        #     reverse-proxy endpoint (localhost / not-CONNECT).
        #   * Claude Code sends unauthenticated HTTP requests to that URL;
        #     the proxy injects `Authorization: Bearer <scoped-key>`
        #     host-side and forwards over TLS to api.anthropic.com.
        #
        # Property: `cat /proc/self/environ` inside the sandbox reveals NO
        # Anthropic secret material, EVER — the key never crosses the bwrap
        # boundary. A pilot fully compromised by a malicious dep cannot
        # exfiltrate the key; the worst case is unauthorized API calls
        # bounded by the scoped key's rate/spend limits.
        #
        # ANTHROPIC_API_KEY is set to a placeholder so Claude Code doesn't
        # short-circuit into "Not logged in" — the proxy overwrites the
        # Authorization header regardless of what the sandbox sent.
        #
        # CLAUDE_CODE_API_BASE_URL (2026-08-05 — anti-jour finding, sami-ratified):
        # ANTHROPIC_BASE_URL covers the Anthropic SDK's message API client, but
        # bundled `claude` v2.1.191 has INTERNAL code paths (auto-update check,
        # session bootstrap, OAuth handshake, telemetry) that hardcode
        # https://api.anthropic.com/... and honor a distinct CC-specific env
        # var — CLAUDE_CODE_API_BASE_URL — for their base URL override. Setting
        # this alongside ANTHROPIC_BASE_URL routes ALL CC-internal traffic
        # through the /anthropic-proxy/* reverse-proxy path where host-side
        # OAuth injection lives. Without it, those internal calls fall through
        # to HTTPS_PROXY CONNECT tunnels carrying the sandbox placeholder key,
        # so they arrive at api.anthropic.com with no usable credential.
        #
        # What that costs has NOT been measured, and this comment used to claim
        # it had been: the chain it asserted — auth rejection into an SDK stall
        # into a turn-1 `idle_timeout` kill, "n=6 dispatches observed" — was
        # REFUTED on 2026-08-29 (mika#2029). Those same sessions show
        # `POST /v1/messages -> 200`, six candidate lineages were eliminated,
        # and the stall cause that was eventually traced to its end lives in
        # claude-pilot#177 (CLOSED 2026-09-11) — upstream of this variable and
        # unaffected by it. The reason to set it is the canary below, which is
        # a measurement; the deleted chain was a plausible story.
        # Found via `strings` on bundled claude binary; verified end-to-end
        # in canary (opus-4-8, stream-json, no --bare) → 1.7s clean completion.
        # γ (MITM CONNECT tunnels) filed as long-term robustness follow-up so
        # we're not dependent on this internal env var indefinitely.
        net_setenv_args+=(
            --setenv ANTHROPIC_BASE_URL "http://127.0.0.1:$_PILOT_EGRESS_TCP_PORT/anthropic-proxy"
            --setenv CLAUDE_CODE_API_BASE_URL "http://127.0.0.1:$_PILOT_EGRESS_TCP_PORT/anthropic-proxy"
            --setenv ANTHROPIC_API_KEY "proxy-managed-no-secret"
            # mika#2572: same placeholder, same reason, for the gh CLI. Without
            # ANY local token gh stops on `gh auth login` before a single
            # network call, so since mika#2056 no pilot could read ticket
            # comments or open a PR (git push kept working: git sends first and
            # lets the proxy authenticate). mika-pilot-github-auth-addon.py
            # strips the client Authorization and sets the real one host-side
            # on api.github.com / github.com, so this value never leaves as a
            # credential — and it carries none.
            #
            # mika#2716: the value is no longer the bare literal but the
            # per-spawn egress sentinel `<prefix>-<32 hex>` that
            # _stage_pilot_egress_sentinel drew and registered host-side. Same
            # prefix on purpose, so every existing guard stays readable by
            # widening its anchor rather than by relaxing it. The variable may
            # hold nothing but a sentinel: scripts/verify-no-secret-in-setenv.sh
            # exempts it by NAME and asserts its provenance.
            --setenv GH_TOKEN "$_PILOT_EGRESS_SENTINEL"
            # γ trust for the helper CA (Vincent-authorized 2026-08-05).
            # NODE_EXTRA_CA_CERTS is ADDITIVE (adds to Node's built-in trust)
            # so bundled claude keeps trusting the system CA for anything else;
            # it covers our api.anthropic.com Node path.
            #
            # mika#2056: GitHub is now MITM'd too, and git / gh / curl / python
            # must trust the mitmproxy CA for github.com + api.github.com. Unlike
            # NODE_EXTRA_CA_CERTS those tools honour GIT_SSL_CAINFO /
            # SSL_CERT_FILE / CURL_CA_BUNDLE / REQUESTS_CA_BUNDLE, which REPLACE
            # the trust store. The old warning here — "do not set SSL_CERT_FILE,
            # it would break github.com verification" — is answered by pointing
            # them at a SUPERSET (system store + mitm CA) that the prologue
            # builds, so nothing loses system trust. Those exports live in
            # $_PILOT_SECRET_PROLOGUE (they depend on a file assembled inside the
            # sandbox), not here.
            --setenv NODE_EXTRA_CA_CERTS "$_PILOT_HELPER_CA_SANDBOX_PATH"
        )
        # sh -c wrapper that starts the shim, waits for it, execs the pilot,
        # cleans up on exit. `exec` in the final position ensures the pilot's
        # exit status becomes the sh's. $_PILOT_SECRET_PROLOGUE is prepended to
        # that script (mika#2039) so any bwrap-materialised secret files are
        # re-exported before anything else runs, and (mika#2056) so the combined
        # CA bundle is assembled and GIT_SSL_CAINFO / SSL_CERT_FILE et al. are
        # exported before the pilot's first `git push` / `gh` call.
        sandbox_entrypoint_prefix="/bin/sh"
    }

    local -a setenv_args=()
    local var
    for var in "${_PILOT_SANDBOX_ENV_ALLOWLIST[@]}"; do
        if [ -n "${!var:-}" ]; then
            setenv_args+=(--setenv "$var" "${!var}")
        fi
    done

    # mika#2039: secret channel. bwrap reads each value from a file descriptor
    # and materialises it as a 0600 read-only file inside the sandbox, so no
    # secret value ever enters the argv that /proc/<pid>/cmdline exposes.
    #
    # Two properties of this block are load-bearing:
    #
    #   1. xtrace is suppressed around it. `dispatch_claude_pilot` runs the
    #      whole dispatch under `set -x` with BASH_XTRACEFD pointed at
    #      $TRACE_FILE, and xtrace expands process substitutions — an
    #      unbracketed `printf` here writes `++ printf %s <token>` into that
    #      file, which _emit_callback tails back to the caller and whose
    #      NAME=value redaction does not match that line shape. Same bracket
    #      as _setup_gh_auth (mika#903), but the prior state is restored
    #      rather than force-enabled: this function also runs from contexts
    #      with no xtrace (the canary, the test suite).
    #
    #   2. the descriptor is allocated by bash (`{var}<`), not hardcoded.
    #      Bash guarantees a number >= 10, which structurally keeps the
    #      channel off fd 9 — already taken by BASH_XTRACEFD for the whole
    #      dispatch — and gives each secret its own descriptor with no
    #      arithmetic and no `eval`. The fd is inherited across exec into
    #      bwrap; it is closed again after the call returns.
    #
    # `printf` is the bash builtin. /usr/bin/printf would put the value back
    # into an argv, which is exactly the defect this closes.
    local -a secret_args=()
    local -a secret_fds=()
    local _sfd _xtrace_was_on=0
    case "$-" in *x*) _xtrace_was_on=1 ;; esac
    { set +x; } 2>/dev/null
    for var in "${_PILOT_SANDBOX_SECRET_ALLOWLIST[@]}"; do
        if [ -n "${!var:-}" ]; then
            unset _sfd
            exec {_sfd}< <(printf '%s' "${!var}")
            secret_args+=(--perms 0600 --ro-bind-data "$_sfd" "$_PILOT_SECRET_DIR_SANDBOX/$var")
            secret_fds+=("$_sfd")
        fi
    done
    if [ "$_xtrace_was_on" -eq 1 ]; then
        set -x
    fi

    # mika#2108 (vol 2): le marqueur du squelette de montage. APRÈS les refus
    # ci-dessus et non avec les autres tableaux de binds, pour la raison du
    # canal de secrets : chaque appel ouvre des descripteurs, et un refus posté
    # entre l'ouverture et la boucle de fermeture les laisserait derrière lui.
    #
    # SOUS SON PROPRE BRACKET `xtrace`, ET PAS POUR LA RAISON DU CANAL DE
    # SECRETS. Le contenu n'est pas un secret ; ce qui est en jeu est la FORME de
    # la trace. `xtrace` expand les substitutions de commande, donc le
    # `$(_pilot_orientation_rule …)` qui compose le texte y écrit
    # `++ printf '%s\n' $'…'` — les douze lignes d'amorçage sur une ligne, deux
    # fois par dispatche — dans un canal de diagnostic que `_emit_callback`
    # renvoie à l'appelant. La garde de forme de mika#2049/mika#2057 (Test 5 de
    # tests/test_sandbox_no_secret_in_argv.sh) refuse TOUTE ligne `++ printf`
    # sans exception, et c'est elle qui a attrapé ce geste avant qu'il ne parte.
    # Son absence d'exceptions est le dispositif : y inscrire ce producteur-ci
    # ouvrirait l'allowlist que mika#2309 condamne, et la prochaine entrée serait
    # une vraie fuite. Le bracket est donc du côté du producteur. Il est séparé
    # de celui du canal de secrets pour que ce commentaire porte sa raison
    # propre ; il réutilise `$_xtrace_was_on`, qui décrit toujours l'état
    # antérieur puisque rien entre les deux ne touche à `xtrace`.
    local -a _PILOT_README_BIND_ARGS=()
    local -a _PILOT_README_FDS=()
    { set +x; } 2>/dev/null
    _pilot_sandbox_readme_args
    if [ "$_xtrace_was_on" -eq 1 ]; then
        set -x
    fi

    # HOME bind property: EACH bind-in HOME must not carry any credential
    # or session token. Enforced by narrow subpaths per family — never bind
    # a whole family directory (~/.claude, ~/.local, ~/.mika) because those
    # roots hold .credentials.json / share/jupyter/*_secret /
    # share/uv/credentials/ / .env respectively. Adding a new bind requires
    # confirming its subtree carries no cred-shaped file (see
    # coherence audit 2026-08-04).
    #
    # L'INVARIANT DE SYMÉTRIE DES DEUX BLOCS CI-DESSOUS, et sa conséquence
    # (mika#2108, vol 2). La portion « binds » des deux argv doit rester
    # identique : les deux blocs divergent légitimement en aval
    # (`net_bwrap_args`, `net_setenv_args`, l'entrypoint), mais pas sur ce qui
    # est monté. Un argument posé sur un seul site produit un bac à sable qui
    # dit la vérité en Phase 2b et MENT en Phase 2a — un défaut invisible à
    # l'usage, puisque Phase 2a est le repli et ne tourne qu'un jour de panne.
    # Rien dans le langage ne garde cette symétrie ; c'est PART E de
    # tests/test_pilot_orientation_block.sh qui la tient, par un compte EXACT de
    # deux sites d'injection et non par une présence.
    local _sandbox_rc=0
    if [ -n "$sandbox_entrypoint_prefix" ]; then
        # Phase 2b mode. Le corps du script est une fonction depuis mika#2077,
        # pour qu'il soit exécutable — et donc mesurable — hors bwrap, et l'argv
        # du pilote y entre en PARAMÈTRES POSITIONNELS. Aucune couche de
        # citation n'est ajoutée ici : voir
        # `_pilot_phase2b_entrypoint_script` pour les trois raisons qui
        # l'interdisent.
        bwrap \
            --as-pid-1 \
            --unshare-user \
            --unshare-pid \
            --unshare-ipc \
            --unshare-uts \
            --unshare-cgroup \
            --new-session \
            --die-with-parent \
            --clearenv \
            --ro-bind /usr /usr \
            --ro-bind-try /lib /lib \
            --ro-bind-try /lib64 /lib64 \
            --ro-bind /bin /bin \
            --ro-bind-try /sbin /sbin \
            --ro-bind /etc /etc \
            --ro-bind-try /opt /opt \
            --dev /dev \
            --proc /proc \
            --tmpfs /tmp \
            --tmpfs /var/tmp \
            --tmpfs /run \
            --tmpfs /home \
            --bind "$WORKTREE_DIR" "$WORKTREE_DIR" \
            ${_PILOT_GITDIR_BIND_ARGS[@]+"${_PILOT_GITDIR_BIND_ARGS[@]}"} \
            ${_PILOT_README_BIND_ARGS[@]+"${_PILOT_README_BIND_ARGS[@]}"} \
            --ro-bind "$_PILOT_GITCONFIG_HOST" "$_PILOT_GITCONFIG_SANDBOX" \
            --setenv GIT_CONFIG_GLOBAL "$_PILOT_GITCONFIG_SANDBOX" \
            --setenv GIT_CONFIG_NOSYSTEM "1" \
            --setenv GIT_TERMINAL_PROMPT "0" \
            --ro-bind-try "$HOME/.local/bin/claude-pilot" "$HOME/.local/bin/claude-pilot" \
            --ro-bind-try "$HOME/.local/share/uv/tools/claude-pilot" "$HOME/.local/share/uv/tools/claude-pilot" \
            --ro-bind-try "/data/workspace/mika-platform/claude-pilot/src" "/data/workspace/mika-platform/claude-pilot/src" \
            --ro-bind-try "$HOME/.claude/plugins" "$HOME/.claude/plugins" \
            --ro-bind-try "$HOME/.claude/settings.json" "$HOME/.claude/settings.json" \
            --ro-bind-try "$HOME/.claude/commands" "$HOME/.claude/commands" \
            --ro-bind-try "$HOME/.claude/hooks" "$HOME/.claude/hooks" \
            --ro-bind-try "$HOME/.nvm/versions" "$HOME/.nvm/versions" \
            --ro-bind-try "$HOME/.cargo/registry" "$HOME/.cargo/registry" \
            --ro-bind-try "$HOME/.cargo/config.toml" "$HOME/.cargo/config.toml" \
            --ro-bind-try "$HOME/.cargo/bin" "$HOME/.cargo/bin" \
            --ro-bind-try "$HOME/.rustup" "$HOME/.rustup" \
            --bind "$HOME/.mika/data/pilot-transcripts" "$HOME/.mika/data/pilot-transcripts" \
            ${_PILOT_LOG_BIND_ARGS[@]+"${_PILOT_LOG_BIND_ARGS[@]}"} \
            "${net_bwrap_args[@]}" \
            "${setenv_args[@]}" \
            "${net_setenv_args[@]}" \
            ${secret_args[@]+"${secret_args[@]}"} \
            --chdir "$WORKTREE_DIR" \
            -- "$sandbox_entrypoint_prefix" -c "$(_pilot_phase2b_entrypoint_script)" \
               mika-pilot-sandbox "$@" || _sandbox_rc=$?
    else
        # Phase 2a fallback: fs cut only, network unrestricted.
        #
        # The `/bin/sh -c` entrypoint at the end of this block exists to run
        # $_PILOT_SECRET_PROLOGUE before the pilot (mika#2039 secret-file
        # re-export + mika#2056 CA-bundle assembly). The original argv rides
        # through as positional parameters, so no second `printf '%q'` quoting
        # layer is introduced, and `exec` in final position keeps the pilot's
        # argv, pid and exit status identical to the bare `-- "$@"` this
        # replaced. Reverting it to `-- "$@"` looks like a simplification and
        # silently drops the prologue. (Phase 2a has no egress proxy, so GitHub
        # auth injection is inactive here — the pilot reaches GitHub tokenless,
        # fail-closed; this is the degraded fallback, same as Anthropic.)
        bwrap \
            --as-pid-1 \
            --unshare-user \
            --unshare-pid \
            --unshare-ipc \
            --unshare-uts \
            --unshare-cgroup \
            --new-session \
            --die-with-parent \
            --clearenv \
            --ro-bind /usr /usr \
            --ro-bind-try /lib /lib \
            --ro-bind-try /lib64 /lib64 \
            --ro-bind /bin /bin \
            --ro-bind-try /sbin /sbin \
            --ro-bind /etc /etc \
            --ro-bind-try /opt /opt \
            --dev /dev \
            --proc /proc \
            --tmpfs /tmp \
            --tmpfs /var/tmp \
            --tmpfs /run \
            --tmpfs /home \
            --bind "$WORKTREE_DIR" "$WORKTREE_DIR" \
            ${_PILOT_GITDIR_BIND_ARGS[@]+"${_PILOT_GITDIR_BIND_ARGS[@]}"} \
            ${_PILOT_README_BIND_ARGS[@]+"${_PILOT_README_BIND_ARGS[@]}"} \
            --ro-bind "$_PILOT_GITCONFIG_HOST" "$_PILOT_GITCONFIG_SANDBOX" \
            --setenv GIT_CONFIG_GLOBAL "$_PILOT_GITCONFIG_SANDBOX" \
            --setenv GIT_CONFIG_NOSYSTEM "1" \
            --setenv GIT_TERMINAL_PROMPT "0" \
            --ro-bind-try "$HOME/.local/bin/claude-pilot" "$HOME/.local/bin/claude-pilot" \
            --ro-bind-try "$HOME/.local/share/uv/tools/claude-pilot" "$HOME/.local/share/uv/tools/claude-pilot" \
            --ro-bind-try "/data/workspace/mika-platform/claude-pilot/src" "/data/workspace/mika-platform/claude-pilot/src" \
            --ro-bind-try "$HOME/.claude/plugins" "$HOME/.claude/plugins" \
            --ro-bind-try "$HOME/.claude/settings.json" "$HOME/.claude/settings.json" \
            --ro-bind-try "$HOME/.claude/commands" "$HOME/.claude/commands" \
            --ro-bind-try "$HOME/.claude/hooks" "$HOME/.claude/hooks" \
            --ro-bind-try "$HOME/.nvm/versions" "$HOME/.nvm/versions" \
            --ro-bind-try "$HOME/.cargo/registry" "$HOME/.cargo/registry" \
            --ro-bind-try "$HOME/.cargo/config.toml" "$HOME/.cargo/config.toml" \
            --ro-bind-try "$HOME/.cargo/bin" "$HOME/.cargo/bin" \
            --ro-bind-try "$HOME/.rustup" "$HOME/.rustup" \
            --bind "$HOME/.mika/data/pilot-transcripts" "$HOME/.mika/data/pilot-transcripts" \
            ${_PILOT_LOG_BIND_ARGS[@]+"${_PILOT_LOG_BIND_ARGS[@]}"} \
            "${setenv_args[@]}" \
            ${secret_args[@]+"${secret_args[@]}"} \
            --chdir "$WORKTREE_DIR" \
            -- /bin/sh -c "$_PILOT_SECRET_PROLOGUE
exec \"\$@\"" mika-pilot-sandbox "$@" || _sandbox_rc=$?
    fi

    # mika#2039: close the secret descriptors, then return the status bwrap
    # actually produced. The order matters — closing first would overwrite
    # `$?` and break the invariant that the pilot's exit status is this
    # function's exit status.
    #
    # mika#2108 (vol 2): the README descriptors ride the SAME loop, and they are
    # here rather than in a second loop of their own for that same written
    # reason — `_sandbox_rc` is already captured, so nothing in this loop can
    # touch the status this function reports. A separate loop placed above the
    # capture would.
    local _cfd
    for _cfd in ${secret_fds[@]+"${secret_fds[@]}"} ${_PILOT_README_FDS[@]+"${_PILOT_README_FDS[@]}"}; do
        exec {_cfd}<&-
    done

    # mika#2766: the spawn is over, so its declared perimeter is over too. HERE
    # and not in the exit trap, because this function runs more than once per
    # dispatch and the nonce of the spawn that just ended is about to be
    # overwritten by the next one's staging. AFTER the fd loop and BEFORE the
    # return, for the mika#2039 reason stated above: `$?` must still be the one
    # bwrap produced when `return` reads it, and `_sandbox_rc` is already
    # captured, so nothing here can touch the status this function reports.
    _unstage_pilot_egress_push_scope
    return "$_sandbox_rc"
}

# --- mika#2121 (U1): the callback always names its PR state ------------------
# Before mika#2121 the three PR-emission sites communicated "no PR" by the
# ABSENCE of a `PR:` line. Four distinct states — no PR on the branch, the `gh`
# query itself failed, $REPO unset, $BRANCH unset — all produced identical
# silence, and the reaper (task_engine/engine.rs) could only write the generic
# `callback_delivered_without_pr_url` motif. That motif is exact on the symptom
# and mute on the cause: 306 parent tasks failed with it and nothing could tell
# a dead pilot from a `gh` outage. These helpers make the contract TOTAL —
# every delivered callback carries exactly one `PR:` or `NO_PR: <reason>` line.

# Classify why a `gh pr list` branch query yielded no PR URL. Pure function.
# Args: $1 repo  $2 branch  $3 gh-exit-code (0 = query ran clean, non-zero = failed)
# Echoes exactly one reason token:
#   repo_unset | branch_unset | gh_query_failed | no_pr_on_branch
# Order matters: an unset repo/branch is diagnosed before the exit code, because
# a query that never had a target to run against tells us nothing about `gh`.
_classify_no_pr_reason() {
    if [ -z "${1:-}" ]; then echo "repo_unset"; return 0; fi
    if [ -z "${2:-}" ]; then echo "branch_unset"; return 0; fi
    if [ "${3:-0}" -ne 0 ]; then echo "gh_query_failed"; return 0; fi
    echo "no_pr_on_branch"
}

# Run `gh pr list` for a branch and echo the PR URL (empty when none). The gh
# exit code is preserved in the global $_LAST_PR_QUERY_RC for _classify_no_pr_reason,
# and on a genuine query failure the (secret-scrubbed) gh stderr is forwarded to
# fd 2 rather than swallowed — the mika#2121 point is that a `gh` outage stops
# being indistinguishable from "no PR on the branch". Sites 1 & 2 (both use
# `gh pr list`) share this; site 3 is a `gh pr create` and is handled inline.
_LAST_PR_QUERY_RC=0
_pr_list_url() {
    local _repo="$1" _branch="$2" _err _url
    _err=$(mktemp "${TMPDIR:-/tmp}/mika-pr-query-err.XXXXXX" 2>/dev/null || echo /dev/null)
    _url=$(gh pr list --repo "senara-solutions/$_repo" --head "$_branch" --json url --jq '.[0].url' 2>"$_err")
    _LAST_PR_QUERY_RC=$?
    if [ "$_LAST_PR_QUERY_RC" -ne 0 ] && [ -s "$_err" ]; then
        echo "dispatch-lib: gh pr list failed (rc=$_LAST_PR_QUERY_RC) for ${_repo} head=${_branch}: $(_scrub_secrets_from_output < "$_err" | tr '\n' ' ' | tail -c 500)" >&2
    fi
    [ "$_err" != /dev/null ] && rm -f "$_err"
    printf '%s' "$_url"
}

# Append exactly one canonical PR-status line to RESULT, stripping any prior
# line-anchored `PR:`/`NO_PR:` first. This keeps the total-output contract true
# BY CONSTRUCTION even when two sites run on one delivery path — site 2 finds no
# PR and writes `NO_PR:`, then the site-3 rescue opens one and writes `PR:`; the
# strip guarantees the delivered callback carries the later, truer line alone
# (never both). $1 is the full line body, e.g. "PR: <url>" or "NO_PR: <reason>".
_set_pr_status_line() {
    RESULT="$(printf '%s' "$RESULT" | sed '/^PR: /d; /^NO_PR: /d')
${1}"
}

# mika#2492 — the sister of the above, for the `Outcome:` line.
#
# Deliberately NOT a reuse of `_set_pr_status_line`: that one knows only
# `PR:`/`NO_PR:` and has never touched `Outcome:`. This one strips any prior
# line-anchored `Outcome:` and appends, which makes the "exactly one `Outcome:`
# line" contract true BY CONSTRUCTION rather than by coincidence of ordering —
# the same property the comment above claims for its elder.
#
# The window it exists for: `_post_flight_recovery` poses an `Outcome:` while
# still inside `_run_claude_pilot` (mika#940 Unit 3), and Path B may later open
# a PR that makes a truer one available. $1 is the full line body, e.g.
# "Outcome: PR_OPENED — <url>".
_set_outcome_line() {
    local _body
    _body="$(printf '%s' "$RESULT" | sed '/^Outcome: /d')"
    # Trim trailing newlines so the appended block always reads as exactly one
    # blank separator, whatever the stripped line left behind.
    while [ "${_body%$'\n'}" != "$_body" ]; do _body="${_body%$'\n'}"; done
    RESULT="${_body}

${1}"
}

# mika#2077 (reprise de mika#2032) — un `PIPELINE FAILURE` périmé est DÉMOTÉ,
# jamais décapité. Filtre pur stdin → stdout.
#
# LE DÉFAUT. Le site qui appelle cette fonction (chemin GROOMED de
# `_iterate_groom_loop`) faisait `sed '/^PIPELINE FAILURE:/d'`. Les messages
# d'échec de ce fichier sont des BLOCS de plusieurs lignes dont une seule porte
# le marqueur : `_classify_terminated_session` en mode `full` écrit la tête, puis
# `Session:`, `Turns:`, `Duration:`, `Halt:`, `Halt class:`, `Retry hint:` et un
# paragraphe. `sed` retirait la tête et laissait tout le corps, orphelin — un
# `Halt class:` sans halte, un `Session:` sans session morte. Le diagnostic
# arrivait tronqué exactement quand il comptait.
#
# POURQUOI DÉMOTER PLUTÔT QUE SUPPRIMER PLUS LARGE. Le `sed` n'existait pas pour
# faire disparaître la prose : le marqueur `PIPELINE FAILURE:` met le callback
# dans la population retryable, lue par
# `milestone_manager::evaluator::dead_cause_of`. Sur un groom qui a convergé ce
# marqueur est FAUX — mais l'échec qu'il introduisait, lui, a bien eu lieu. Ce
# qui doit disparaître est donc le marqueur, pas l'événement. Le lecteur voit
# alors qu'un échec a été posé PUIS dépassé, là où la suppression l'effaçait.
# La forme n'est pas inventée ici : le même chemin dev-groom porte déjà
# « Demoted from PIPELINE FAILURE to advisory note (mika#1303) », pour le même
# motif — un fait réel dont le marqueur était faux.
#
# La frontière « supprimer jusqu'à la prochaine ligne vide », premier remède
# proposé par mika#2032, est MESURÉE FAUSSE sur les messages réels : dans tous
# les blocs concernés la première ligne vide suit IMMÉDIATEMENT le marqueur, donc
# ce strip retirerait la tête ET le séparateur, collant `Session:` au texte qui
# précède. Strictement pire que le `sed`.
#
# `PIPELINE FAILURE:` DOIT DISPARAÎTRE DE LA LIGNE, pas seulement de sa tête :
# `evaluator.rs` lit en `contains`, non ancré. Une démotion qui garderait le
# marqueur en milieu de ligne reconduirait la forme « ancrée à l'écriture, non
# ancrée à la lecture » que mika#2590 a fermée sur `Outcome:`.
#
# L'ANCRAGE EN ENTRÉE EST CONSERVÉ, lui. Une ligne portant `PIPELINE FAILURE:`
# ailleurs qu'en tête — la prose d'un plan, un extrait de log cité dans un
# diagnostic — n'est pas touchée : c'est le comportement du `sed` d'origine, et
# le périmètre de ce vol est le résidu orphelin, pas l'ancrage.
#
# TOUS les marqueurs ancrés sont démotés, pas seulement le premier : un `RESULT`
# peut porter deux blocs d'échec (le post-flight de `_run_claude_pilot`, puis la
# validation de plan).
#
# `awk` et non `sed`: le remplacement est posé par `index`/`substr` sur des
# chaînes littérales, donc ni le marqueur ni le texte démoté ne sont relus comme
# motif ou comme remplacement — la même raison qui a mis `awk` au site
# `_outcome_line` de `_guard_empty_cycle_output`. `LC_ALL=C` pour que `index` et
# `substr` comptent des OCTETS : toute autre ligne doit passer octet pour octet,
# y compris une prose accentuée.
#
# Les deux littéraux s'arrêtent au `:` — sans l'espace qui le suit dans tous les
# messages réels. C'est délibéré : l'ancrage reconnu devient bit pour bit celui
# du `sed` d'origine (`/^PIPELINE FAILURE:/`), donc la démotion ne peut pas
# RÉTRÉCIR la population que le site traitait, et une ligne du jour où un
# producteur oublierait l'espace ne repartirait pas avec son marqueur intact.
# L'espace de la ligne réelle est porté par le reste de la ligne et survit tel
# quel, ce qui rend la tête démotée identique à celle que le plan donne.
_DEMOTED_PIPELINE_FAILURE_PREFIX='Superseded (grooming converged, mika#2077):'
_demote_pipeline_failure_markers() {
    LC_ALL=C awk -v marker='PIPELINE FAILURE:' \
                 -v repl="$_DEMOTED_PIPELINE_FAILURE_PREFIX" '
        index($0, marker) == 1 { print repl substr($0, length(marker) + 1); next }
        { print }
    '
}

# mika#2634 — the exit code under which the pre-flight stamps "the LAUNCHER did
# not start", as opposed to "a pilot failed".
#
# **The fact is stamped by its producer, never inferred by the engine.** The
# ticket proposed the conjunction "non-zero exit AND no claude-pilot log", and
# that predicate has four measurable false positives in this repo: the
# containment refusal (exit 78, mika#2049 — no log either, and a cause the
# refusal text already names), the mika#2012 `already_groomed` refusal and the
# dry-run (both exit 0, so the conjunction only looks safe), and the mika#2536
# `cwd-guard` refusal on a sibling skill. It would also create a SECOND reader
# of `<pilot_log_dir>/<task-id>.log`, whose first is
# `task_engine::engine::probe_pilot_log_signal` (mika#2277) — the duplication
# class mika#2158 had to close. House doctrine, written three times: *PR origin
# is a fact stamped by its producer, never reconstructed afterwards* (mika#2026),
# *the engine is told, never derives* (mika#2249), *la cible PR est dite, jamais
# dérivée* (mika#2368, which condemns the LATE derivation by name — the one made
# at the instant the failure is no longer recoverable).
#
# **79 is free, and the neighbourhood is why.** 78 is taken by the containment
# refusal — same semantic family, "nothing was launched" — 64..78 are the
# `sysexits.h` range, and 126/127/128+ are reserved by the shell.
#
# **Named cost:** the value is written twice, here and in Rust
# (`skills::executor::EXIT_PILOT_LAUNCHER_DEAD`). No cross-language
# single-source exists; this is the same duplication mika#2520 had to accept for
# `GIT_OPS_PROTECTED_BRANCHES`. It is **guarded** by a Rust source scan that
# reads this literal from this file, in BOTH directions
# (`skills::executor::tests::mika2634::*`) — the shape
# `check-dispatch-seats-declared.sh` already uses.
_EXIT_LAUNCHER_DEAD=79

# mika#749: TERM trap writes cancel discriminator before exit.
# Convention: reason file at /tmp/mika-cancel-reason-$$ (PID-based).
# cancel_task pre-writes CANCELLED_BY_OPERATOR before SIGTERM; this trap
# writes CANCELLED_BY_SIGNAL only if no reason file exists yet (the "if
# not exists" check ensures operator pre-write wins the race).
_dispatch_lib_term_trap() {
    if [ ! -e "/tmp/mika-cancel-reason-$$" ]; then
        echo "STATUS=CANCELLED_BY_SIGNAL" > "/tmp/mika-cancel-reason-$$" 2>/dev/null || true
    fi
    exit 143
}

_dispatch_lib_exit_trap() {
    _EXIT_CODE=$?
    # mika#2155: crash/cancel backstop for the claim — the nominal path already
    # released in _deliver_callback (and lowered the flag, so this is a no-op
    # there). Before the CALLBACK_SENT guard on purpose: the nominal path
    # returns early there, and a failed nominal release still needs this retry.
    _release_issue_seat "$REPO" "$ISSUE_NUM" || true
    # mika#2766: crash/cancel backstop for the push perimeter, same shape and
    # same reason as the line above. The nominal path already unregistered at
    # spawn end and lowered the flag, so this is a no-op there. It catches only
    # the dispatch that died between the sandbox returning and this trap — a
    # SIGKILL gets neither, which is what the addon's TTL is for. Before the
    # CALLBACK_SENT guard, like its neighbour, because that guard returns early.
    _unstage_pilot_egress_push_scope || true
    # Cleanup fuzzy-match side-channel tmpfile (mika#1272)
    rm -f "${_DISPOSITION_FUZZY_FILE:-}" 2>/dev/null
    # Cleanup arch-disposition refusal side-channel tmpfile (mika#2194, vol 5).
    # Nettoyé APRÈS que `_deliver_callback` a annexé le motif sur le chemin
    # nominal — ce trap tourne après lui — et avant le callback que ce trap
    # délivre lui-même. Le résidu d'un `$$` recyclé annoncerait un refus qui
    # n'a pas eu lieu : le retrait est une condition de justesse.
    rm -f "${_ARCH_DISPOSITION_REFUSAL_FILE:-}" 2>/dev/null
    # Cleanup architect-stderr side-channel tmpfile (mika#2278)
    rm -f "${_ARCH_ASK_STDERR_FILE:-}" 2>/dev/null
    # Guard: skip if already delivered or no task ID
    [ "$CALLBACK_SENT" -eq 1 ] && { [ -n "$STDOUT_FILE" ] && rm -f "$STDOUT_FILE"; [ -n "$STDERR_FILE" ] && rm -f "$STDERR_FILE"; rm -f "$TRACE_FILE"; return; }
    [ -z "$TASK_ID" ] && { [ -n "$STDOUT_FILE" ] && rm -f "$STDOUT_FILE"; [ -n "$STDERR_FILE" ] && rm -f "$STDERR_FILE"; rm -f "$TRACE_FILE"; return; }
    # Try to recover result from stdout file if RESULT was never populated.
    if [ -z "$RESULT" ] && [ -n "$STDOUT_FILE" ] && [ -f "$STDOUT_FILE" ]; then
        _RECOVERED_RAW=$(cat "$STDOUT_FILE" 2>/dev/null)
        # Issue #135: extract first JSON line from possible preamble (dotenvx banner)
        _RECOVERED=$(printf '%s\n' "$_RECOVERED_RAW" | grep -m1 '^{' || true)
        : "${_RECOVERED:=$_RECOVERED_RAW}"
        _STATUS=$(printf '%s\n' "$_RECOVERED" | jq -r '.status // empty' 2>/dev/null)
        if [ -n "$_STATUS" ]; then
            RESULT="claude-pilot completed (status: ${_STATUS}, recovered from crash).
Exit code: ${_EXIT_CODE}
Stdout recovered from file."
        fi
    fi
    # Capture stderr tail on crash path BEFORE deleting the file (#104)
    # Scrub secrets from stderr to prevent PAT leakage in callback delivery (mika#903).
    if [ -z "$RESULT" ] && [ -n "$STDERR_FILE" ] && [ -f "$STDERR_FILE" ]; then
        _STDERR_TAIL=$(tail -c 10000 "$STDERR_FILE" 2>/dev/null | _scrub_secrets_from_output)
        if [ -n "$_STDERR_TAIL" ]; then
            RESULT="HANDLER CRASH (exit code ${_EXIT_CODE}). Script failed before building result.

Stderr (last 10KB):
${_STDERR_TAIL}"
        fi
    fi
    # Clean up temp files AFTER capture
    [ -n "$STDOUT_FILE" ] && rm -f "$STDOUT_FILE"
    [ -n "$STDERR_FILE" ] && rm -f "$STDERR_FILE"
    if [ -z "$RESULT" ]; then
        RESULT="HANDLER CRASH (exit code ${_EXIT_CODE}). Script failed before building result."
    fi
    # --- Diagnostic trace tail (mika#887) ---
    # Scrub secrets from trace tail to prevent PAT leakage in callback delivery (mika#903).
    if [ -f "$TRACE_FILE" ]; then
        case "$RESULT" in
            "HANDLER CRASH"*|"LAUNCHER DEAD"*)
                # Crash path: append trace tail, preserve file for forensics
                #
                # mika#2634 — `LAUNCHER DEAD` joins the pattern, and it is the
                # half of AC3 that carries the cause rather than the remedy.
                # The pre-flight smoke test runs `claude-pilot --help … 2>&9`,
                # so the interpreter's own diagnosis (the measured
                # `ModuleNotFoundError: No module named 'claude_pilot'`) is
                # ALREADY on disk in `$TRACE_FILE` — the ticket's AC3 is a
                # question of ORDER, not of instrumentation. Without this arm
                # the `*)` branch below deletes that file and the cause is lost
                # exactly on the path that was filed for losing it.
                _TRACE_TAIL=$(tail -50 "$TRACE_FILE" 2>/dev/null \
                    | _scrub_secrets_from_output \
                    | sed 's/^/    /')
                if [ -n "$_TRACE_TAIL" ]; then
                    RESULT="${RESULT}

Trace tail (last 50 lines):
${_TRACE_TAIL}"
                fi
                ;;
            *)
                # Success/recovery path: clean up trace file
                rm -f "$TRACE_FILE"
                ;;
        esac
    fi
    # Issue #138: best-effort PR URL discovery on crash recovery path.
    # mika#2121 (U1): even the crash path now names its PR state. An else on both
    # guards means a crash callback carries `NO_PR: <reason>` instead of silence,
    # so the reaper can tell a crashed-with-no-PR run from a `gh` outage.
    if [ -n "$REPO" ] && [ -n "$BRANCH" ]; then
        _PR_URL=$(_pr_list_url "$REPO" "$BRANCH")
        if [ -n "$_PR_URL" ]; then
            # mika#2026: stamp origin on the artefact itself. Fail-open — a
            # missing marker costs an `unknown` row in the report, never a dispatch.
            _stamp_pr_origin "$REPO" "$_PR_URL" loop || true
            _set_pr_status_line "PR: ${_PR_URL}"
        else
            _set_pr_status_line "NO_PR: $(_classify_no_pr_reason "$REPO" "$BRANCH" "$_LAST_PR_QUERY_RC")"
        fi
    else
        _set_pr_status_line "NO_PR: $(_classify_no_pr_reason "$REPO" "$BRANCH" 0)"
    fi
    # mika#1996: this trap delivers its own callback instead of calling
    # _deliver_callback, so the gate has to be applied here too — otherwise the
    # crash path is a hole in a control that only counts if it has none. It runs
    # AFTER the PR discovery above (whose `PR:` line is production evidence) and
    # BEFORE the cancel prefix below, which must stay the first line the mika-dev
    # parser sees. Same rule as in _deliver_callback: delivery outranks measurement.
    _gate_non_empty_cycle || echo "cycle_output.gate_error: the non-empty-output gate failed (rc=$?) — delivering the crash callback unchanged" >&2

    # --- Cancel discriminator envelope prefix (mika#749) ---
    # Read the reason file written by cancel_task (CANCELLED_BY_OPERATOR) or
    # the TERM trap (CANCELLED_BY_SIGNAL). Prefix the RESULT so the consumer
    # (mika-dev callback parser) sees the STATUS= line first.
    _CANCEL_REASON=""
    if [ -f "/tmp/mika-cancel-reason-$$" ]; then
        _CANCEL_REASON=$(cat "/tmp/mika-cancel-reason-$$" 2>/dev/null || true)
        rm -f "/tmp/mika-cancel-reason-$$" 2>/dev/null || true
    fi
    if [ -n "$_CANCEL_REASON" ]; then
        RESULT="${_CANCEL_REASON}

Original exit code: ${_EXIT_CODE}
${RESULT}"
    fi

    RESULT=$(printf '%s' "$RESULT" | head -c 92000)
    set +e
    if [ -n "$AGENT" ]; then
        mika ask --task-id "$TASK_ID" --task-complete --agent "$AGENT" -- "$RESULT"
    else
        mika ask --task-id "$TASK_ID" --task-complete -- "$RESULT"
    fi
    CALLBACK_SENT=1
    set -e
}

# ===========================================================================
# mika#2811 — la provenance d'un refus de dispatch est un FORMAT DE FIL
# ===========================================================================
#
# Ce nom de champ a DEUX moitiés : `ready_label_handler` le pose dans l'entrée
# de dispatch sous `executor::INTERNAL_GROOM_CAUSE_FIELD`, `_parse_input_json`
# le lit ici. Une divergence ne casse rien le jour où elle est écrite — le
# moteur continue de poser, le shell continue de ne rien trouver, et le
# désarmement devient inopérant EN SILENCE : la porte de mika#2012 reste armée,
# `already_groomed` revient, et le reconciler re-drive. C'est exactement la
# boucle du § 1.1 de mika#2811, avec tous les tests comportementaux des deux
# côtés verts.
#
# D'où une constante nommée de chaque côté et un scan de synchronisation
# shell ↔ Rust (`canonical_tokens::tests::mika2811_le_nom_du_champ_de_cause_est_synchronise_shell_a_rust`),
# qui exige cette ligne-ci à l'octet près, en colonne 0. Site de définition
# UNIQUE côté shell : la lecture passe par la constante, jamais par le littéral
# retapé.
#
# Le préfixe `__internal_` marque le champ comme moteur-interne : le
# `tools.json` de dev-groom NE le déclare PAS, et un test Rust lit le fichier
# pour le tenir. Un LLM qui pourrait poser ce champ désarmerait la porte de
# mika#2012 sur n'importe quel ticket — or cette porte existe contre une boucle
# qu'un LLM a produite (mika#2425 : l'omission de la surface d'outil EST le
# refus).
GROOM_FORCE_CAUSE_FIELD="__internal_groom_cause"

_parse_input_json() {
    # Read input JSON from stdin
    INPUT=$(cat)

    # Parse callback fields injected by the long-running executor
    TASK_ID=$(printf '%s\n' "$INPUT" | jq -r '.__mika_task_id // empty')
    AGENT=$(printf '%s\n' "$INPUT" | jq -r '.__mika_agent // empty')

    # mika#2811 — la provenance du refus de la porte de dispatch, posée par le
    # moteur et par lui seul. Lue PAR LA CONSTANTE (`--arg f`), jamais par le
    # littéral retapé : c'est ce qui fait du scan de parité un scan à un seul
    # site de chaque côté. Absente sur tout dispatch que le moteur n'a pas routé
    # au groom faute de preuve, et sur tout `run_claude_pilot_groom` ouvert par
    # un tour LLM — le flux opérateur de mika#1173 garde son comportement,
    # porte de mika#2012 comprise.
    GROOM_FORCE_CAUSE=$(printf '%s\n' "$INPUT" | jq -r --arg f "$GROOM_FORCE_CAUSE_FIELD" '.[$f] // empty')

    if [ -z "$TASK_ID" ]; then
        echo "Error: no __mika_task_id in input (not running as long-running handler?)" >&2
        exit 1
    fi

    # Parse user-provided fields
    SKILL=$(printf '%s\n' "$INPUT" | jq -r '.skill // empty')
    PROMPT=$(printf '%s\n' "$INPUT" | jq -r '.prompt // empty')
    USER_TASK_ID=$(printf '%s\n' "$INPUT" | jq -r '.task_id // empty')
    DRY_RUN=$(printf '%s\n' "$INPUT" | jq -r '.dry_run // empty')
    ITERATION_CTX=$(printf '%s\n' "$INPUT" | jq -r '.iteration_context // empty')
}

_validate_inputs() {
    # Structured validation errors (#955): emit parseable JSON to stderr so that
    # the exit trap delivers an actionable error (not a generic crash string).
    # Downstream consumers (mika-dev's callback turn) can `jq` the result to
    # distinguish "LLM forgot a required field" (retry-safe) from "handler bug" (escalate).
    if [ -z "$SKILL" ]; then
        printf 'DISPATCH_VALIDATION_ERROR: {"error":"missing_required_field","field":"skill","valid_values":["dev-pilot","dev-groom"],"reason":"The skill field is required but was not provided in the tool call."}\n' >&2
        exit 1
    fi

    # Skill validation is handled by the case switch in dispatch_claude_pilot
    # which derives ENTRY_COMMAND from SKILL. Unknown skills exit 1 there.

    if [ -z "$PROMPT" ]; then
        printf 'DISPATCH_VALIDATION_ERROR: {"error":"missing_required_field","field":"prompt","reason":"The prompt field is required but was not provided in the tool call."}\n' >&2
        exit 1
    fi

    if [ -z "$USER_TASK_ID" ]; then
        printf 'DISPATCH_VALIDATION_ERROR: {"error":"missing_required_field","field":"task_id","reason":"The task_id field is required but was not provided in the tool call."}\n' >&2
        exit 1
    fi

    # Reject non-UUID task_id at the handler boundary (#958)
    if ! grep -qiE -- '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' <<<"$USER_TASK_ID"; then
        # Sanitize value for JSON safety: escape backslashes and double-quotes.
        _sanitized_tid=$(printf '%s' "$USER_TASK_ID" | sed 's/\\/\\\\/g; s/"/\\"/g' | head -c 200)
        printf 'DISPATCH_VALIDATION_ERROR: {"error":"invalid_uuid","field":"task_id","value":"%s","reason":"task_id must be a valid UUID (36-char format like 15383984-a3e7-41bf-ac6f-630ba9a89d63). Got a non-UUID string — this is likely an unsubstituted template placeholder."}\n' "$_sanitized_tid" >&2
        exit 1
    fi
}

_scrub_secrets_from_output() {
    # Redact known secret patterns from diagnostic output before callback delivery (mika#903).
    # Covers: env var assignments (GH_APP_TOKEN=..., MIKA_*=..., GH_TOKEN=...),
    #         fine-grained PATs (github_pat_*), classic PATs (ghp_*),
    #         GitHub App installation tokens (ghs_*), and user-to-server OAuth tokens (ghu_*).
    sed -E 's/(GH_APP_TOKEN|GH_TOKEN|MIKA_[A-Z_]*TOKEN|MIKA_[A-Z_]*API_KEY|MIKA_[A-Z_]*PRIVATE_KEY)=[^ ]*/\1=<REDACTED>/g' \
        | sed -E 's/github_pat_[A-Za-z0-9_]+/<REDACTED_PAT>/g' \
        | sed -E 's/gh[spu]_[A-Za-z0-9_]+/<REDACTED_TOKEN>/g'
}


_setup_gh_auth() {
    # Suppress xtrace to prevent PAT from appearing in trace logs (mika#903).
    { set +x; } 2>/dev/null
    # GitHub App installation token for gh CLI.
    # See mika#520 for context on why we check GH_TOKEN before calling gh auth login.
    if [ -z "${GH_TOKEN:-}" ]; then
        GH_APP_TOKEN=$(mika ${AGENT:+--agent "$AGENT"} token github 2>/dev/null)
        if [ -n "$GH_APP_TOKEN" ]; then
            echo "$GH_APP_TOKEN" | gh auth login --with-token 2>/dev/null
            unset GH_APP_TOKEN
            gh auth switch --user "mika-platform-bot[bot]" 2>/dev/null || true
        else
            echo "WARNING: mika token github failed — gh CLI will fall back to host credentials" >&2
        fi
    fi
    # Re-enable xtrace (was set by dispatch_claude_pilot before calling us).
    # GH_APP_TOKEN is already unset above, so set -x won't leak it.
    set -x
}

_scrub_env() {
    unset MIKA_ANTHROPIC_API_KEY MIKA_INTERNAL_TOKEN MIKA_OPENAI_API_KEY MIKA_BRAVE_API_KEY
}

# ---------------------------------------------------------------------------
# mika#1943 — un chemin qu'on ne peut pas PROUVER worktree n'est pas supprimé
# ---------------------------------------------------------------------------
#
# L'incident du 28/07 : un nettoyage automatisé a emporté `/data/workspace/bbytaa`,
# un répertoire qui n'était protégé par aucune liste — il était protégé par les
# instantanés btrbk qui l'encadraient. Le ticket prescrivait une **denylist**
# (`^/data/workspace/[^/]+/?$` refusé). Ce qui est livré ici est l'inverse, et
# strictement plus fort : une **allowlist positive**, alignée terme pour terme sur
# `worktree_reaper::is_managed_worktree_path` (mika#2420, `crates/mika-agent/src/`).
#
# Trois raisons, dont la troisième décide :
#
#   1. Une denylist est fausse le jour où un répertoire précieux n'y figure pas —
#      c'est-à-dire le jour où elle servirait. `/data/workspace/bbytaa` n'aurait
#      été dans aucune liste écrite avant lui.
#   2. Deux sémantiques opposées pour une même question dans un même dépôt est la
#      divergence programmée que `grooming_marker` (mika#2158) a dû fermer une
#      fois : deux prédicats répondant différemment à « ce chemin est-il
#      supprimable ». Le reaper décide par allowlist ; cette garde aussi.
#   3. `/data/workspace/` est le disque de cette machine, pas une propriété du
#      système. Coder ce préfixe en dur ne protégerait que gentux et serait muet
#      partout ailleurs — un garde-fou qui *paraît* poser une règle générale.
#      `/.claude/worktrees/` est, lui, une propriété structurelle du layout.
#
# L'asymétrie qui décide du fail-safe, écrite avant le reste : un faux négatif
# laisse un worktree résiduel sur le disque — le reaper mika#2420 le ramasse au
# tick suivant, ou l'opérateur ; coût borné, quelques Go, temporaire. Un faux
# positif supprime un répertoire qui n'est pas un worktree : irréversible, et
# c'est l'incident du 28/07. **Donc tout terme illisible conserve**, exactement
# comme le reaper, délibérément, pour que les deux gardes ne puissent pas se
# contredire.
#
# Une fonction, et pas une garde recopiée à chaque site : il y a cinq sites
# destructifs dans ce fichier, donc cinq occasions de diverger.
#
# Les marqueurs `# mika1943:T<n>` en fin de ligne ne sont pas décoratifs : la
# suite de tests neutralise **un** terme à la fois par `sed` et vérifie que le
# refus correspondant disparaît. Renommer un marqueur ou fusionner deux termes
# fait rougir `MUTATION_ABSENTE` plutôt que de désarmer la vérification en
# silence. Une conjonction ne se teste pas en désarmant tous ses termes ensemble
# (leçon mika#2277).
_MIKA_MANAGED_WORKTREE_SEGMENT='/.claude/worktrees/'

# Émetteur du refus. Séparé de la décision : celle-ci a un lecteur unique, mais
# dire le refus n'est pas décider. Sans cette ligne, un refus se lirait
# exactement comme une absence de travail (classe mika#2205).
_refuse_unsafe_removal() {
    echo "dispatch_lib_unsafe_removal_refused: site=$1 term=$3 path='$2' (mika#1943)" >&2
}

# Args: $1 = chemin candidat, $2 = nom du site appelant (pour le diagnostic).
# Rend 0 si le chemin est un worktree géré supprimable, non-zéro sinon.
_assert_removable_worktree_path() {
    local path="${1-}" site="${2:-unknown}"
    case "$path" in "") _refuse_unsafe_removal "$site" "$path" empty; return 1 ;; esac                                            # mika1943:T1
    case "$path" in /*) : ;; *) _refuse_unsafe_removal "$site" "$path" not_absolute; return 1 ;; esac                             # mika1943:T2
    case "$path" in */../*|*/..) _refuse_unsafe_removal "$site" "$path" parent_dir_component; return 1 ;; esac                    # mika1943:T3
    case "$path" in *"$_MIKA_MANAGED_WORKTREE_SEGMENT"*) : ;; *) _refuse_unsafe_removal "$site" "$path" outside_managed_root; return 1 ;; esac  # mika1943:T4
    return 0
}

# ─────────────────────────────────────────────────────────────────────────────
# _stash_and_remove_worktree — retirer un worktree sans rien perdre
#
# mika#2976. SITE UNIQUE du geste « ce worktree doit disparaître, et ce qu'il
# porte de non commité doit rester récupérable ». Deux appelants dans
# `_set_up_worktree` : le relic non canonique (mika#1472, son auteur d'origine)
# et la branche d'un vol atterri (`_reset_spent_branch`). C'est le MÊME geste,
# écrit une fois — pas une seconde discipline de nettoyage à maintenir en
# parallèle de celle-ci.
#
# Args :
#   $1 repo_dir   — le dépôt qui porte le registre de worktrees
#   $2 remove_dir — le worktree à retirer
#   $3 recover_in — le worktree que l'indice de récupération nomme. TROISIÈME
#                   argument, et non `$2` relu, parce que les deux DIFFÈRENT au
#                   site du relic : on retire `$existing_wt`, qui n'existera plus
#                   quand un opérateur lira le message, et on nomme le worktree
#                   CANONIQUE. Jamais le checkout principal : y appliquer l'état
#                   non commité d'un worktree est la signature exacte du sinistre
#                   du 2026-09-21 (mika#2449 — staged + modified sur main,
#                   rebuild bloqué). Le confondre avec `$2` est précisément le
#                   défaut que mika#2449 a fermé, donc il est explicite ici
#                   plutôt que capturé d'une globale.
#   $4 branch     — pour nommer le stash
#   $5 site       — nom de site pour `_assert_removable_worktree_path`, donc
#                   trace d'audit d'un refus de suppression (mika#1943)
#
# Rend 0 si le worktree a été retiré, non-zéro si la garde mika#1943 a REFUSÉ le
# chemin — et alors rien n'a été retiré, l'appelant décide. Le sens de
# l'asymétrie est celui de mika#1943 : un worktree résiduel contre une
# suppression irréversible.
_stash_and_remove_worktree() {
    local repo_dir="${1-}" remove_dir="${2-}" recover_in="${3-}" branch="${4-}" site="${5:-unknown}"

    if [ -d "$remove_dir" ]; then
        local dirty_state
        dirty_state=$(git -C "$remove_dir" status --porcelain 2>/dev/null || true)
        if [ -n "$dirty_state" ]; then
            local stash_name
            stash_name="dispatch-lib-stale-worktree-cleanup-$(printf '%s' "$branch" | tr / -)-$(date -u +%Y%m%dT%H%M%SZ)"
            if git -C "$remove_dir" stash push --include-untracked -m "$stash_name" >/dev/null 2>&1; then
                local stash_sha
                stash_sha=$(git -C "$remove_dir" rev-parse --verify --quiet 'stash@{0}' 2>/dev/null || true)
                # mika#2449: the recovery hint names the CANONICAL worktree
                # (`$recover_in`), never the primary/deployment checkout and never
                # `$remove_dir` (removed below, so the hint would fail the moment
                # an operator reads it). The stash stack is shared repo-wide, so
                # the SHA resolves from any worktree of the repo.
                # Held by a source scan in test-dispatch-lib.sh (allowlist empty).
                echo "[dispatch-lib] stashed dirty state from $remove_dir as: $stash_name (sha: ${stash_sha:-<unknown>}; recover with: git -C $recover_in stash apply ${stash_sha:-<sha>} — in the canonical worktree, NOT in the primary checkout)" >&2
            else
                echo "[dispatch-lib] stash push failed or nothing to stash in $remove_dir; proceeding with remove" >&2
            fi
        fi
    fi

    # mika#1943: un worktree vient du registre git, donc `git worktree remove`
    # le refuserait s'il n'en était pas un — mais c'est git qui protège, pas
    # dispatch-lib, et un registre porte ce qu'on y a mis. Le passage par la
    # garde est OBLIGATOIRE à tout site de suppression, sans exception.
    if ! _assert_removable_worktree_path "$remove_dir" "$site"; then
        return 1
    fi
    git -C "$repo_dir" worktree remove --force "$remove_dir" 2>/dev/null || true
    return 0
}

# ─────────────────────────────────────────────────────────────────────────────
# _branch_cumulative_absorbed — le patch CUMULÉ de la branche est-il sur `main` ?
#
# mika#2976 vol 2, plan § 1.4 et § 5.1. SITE UNIQUE de l'étage E2. Le vol 1
# comparait le patch-id de CHAQUE commit ; un squash fusionne N patchs en un
# seul, dont le patch-id n'égale celui d'aucun des N, et chaque vol porte au
# moins deux commits (le plan puis le code). Tout vol suivant s'arrêtait donc
# en `BRANCH_HAS_UNMERGED_WORK` (mika#2958, 2026-10-31, `59010336a` contre le
# squash `fcb5148fd`). Ici l'unité de comparaison est le diff
# `merge_base..tip` : mesuré, son patch-id est exactement celui du squash
# (`402470424f…`). Les deux côtés sont calculés en `-U0` : `patch-id --stable`
# ignore numéros de ligne et espaces mais hache le contexte, et le contexte est
# précisément ce que le rebase d'un squash avant son atterrissage peut changer.
#
# Deux critères écartés par la mesure, à ne pas réessayer : le diff
# `origin/main` contre la tête, restreint aux fichiers de la branche, n'est pas
# directionnel (il voit le retard de la branche comme du travail) ; et
# `merge-tree --write-tree origin/main <tip>` conflicte dès que `main` a réécrit
# les mêmes lignes après l'atterrissage.
#
# Args : $1 repo_dir, $2 tip (un sha)
# Rend 0 si le patch cumulé est retrouvé sur `main` (ou vide), 1 sinon.
# Pose `_BRANCH_CUMULATIVE_REASON` : absorbed | empty_patch | no_merge_base |
#   window_too_large | unreadable_patch_id | not_found. Seul `not_found` est
#   du travail réel ; les autres sont des non-mesures, et aucune ne vaut
#   absorption — une non-mesure qui vaudrait `spent` ferait réinitialiser une
#   branche dont on ne sait rien.
#
# Le plafond de la fenêtre balayée : 1,77 s mesurées pour 600 commits le
# 2026-10-31, donc ~3 s au plafond. Une constante nommée, pas un littéral au
# site d'usage, pour survivre à la prochaine recalibration.
_BRANCH_REUSE_WINDOW_MAX=1000

_branch_cumulative_absorbed() {
    local repo_dir="${1-}" tip="${2-}"
    local merge_base="" window="" max="" cum="" scan=""
    _BRANCH_CUMULATIVE_REASON=""

    merge_base=$(git -C "$repo_dir" merge-base origin/main "$tip" 2>/dev/null) || merge_base=""
    if [ -z "$merge_base" ]; then
        _BRANCH_CUMULATIVE_REASON="no_merge_base"
        return 1
    fi

    # Le coût se mesure AVANT de le payer. Un plafond illisible est traité
    # comme dépassé : la non-mesure arrête, elle ne réinitialise pas.
    max="${_BRANCH_REUSE_WINDOW_MAX-}"
    window=$(git -C "$repo_dir" rev-list --count "$merge_base..origin/main" 2>/dev/null) || window=""
    case "$max" in ''|*[!0-9]*) _BRANCH_CUMULATIVE_REASON="window_too_large"; return 1 ;; esac
    case "$window" in ''|*[!0-9]*) _BRANCH_CUMULATIVE_REASON="unreadable_patch_id"; return 1 ;; esac
    if [ "$window" -gt "$max" ]; then
        _BRANCH_CUMULATIVE_REASON="window_too_large"
        return 1
    fi

    # Le diff vide se décide sur le DIFF, pas sur le silence de `patch-id` :
    # `patch-id` rend zéro ligne sur un diff vide, et zéro ligne est aussi ce
    # qu'une erreur produit. Une branche qui n'apporte rien n'a rien à perdre.
    if git -C "$repo_dir" diff --quiet "$merge_base" "$tip" 2>/dev/null; then
        _BRANCH_CUMULATIVE_REASON="empty_patch"
        return 0
    fi

    # `-U0` des DEUX côtés, et ce n'est pas un détail. `patch-id --stable`
    # ignore numéros de ligne et espaces, mais il HACHE les lignes de contexte.
    # Un commit tiers atterri sur `main` entre la merge-base et le squash, à
    # trois lignes ou moins d'un hunk de la branche, change le contexte du
    # squash et donc son patch-id : en `-U3`, une branche entièrement absorbée
    # sortait `not_found`, c'est-à-dire `work` (relevé par la revue du vol 2,
    # reproduit : `854db6a4…` contre `4259ad0b…` en `-U3`, `eede3fa7…` des deux
    # côtés en `-U0`). Sans contexte, le patch-id ne porte que les noms de
    # fichiers et les lignes ajoutées et retirées : le contenu, rien d'autre.
    cum=$(git -C "$repo_dir" diff -U0 "$merge_base" "$tip" 2>/dev/null \
        | git -C "$repo_dir" patch-id --stable 2>/dev/null | awk 'NR == 1 {print $1}')
    case "$cum" in ''|*[!0-9a-f]*) _BRANCH_CUMULATIVE_REASON="unreadable_patch_id"; return 1 ;; esac

    # `--no-merges` explicite : un merge n'a pas de patch-id exploitable, et un
    # squash n'est jamais un merge. Les patch-ids sont capturés AVANT le `grep -q`,
    # jamais pipés dedans : `grep -q` sort au premier match, et sous `pipefail`
    # le producteur tué par SIGPIPE ferait lire 141 comme `not_found` (mika#2055).
    local ids=""
    if ! scan=$(git -C "$repo_dir" log -p -U0 --no-merges "$merge_base..origin/main" 2>/dev/null); then
        _BRANCH_CUMULATIVE_REASON="unreadable_patch_id"
        return 1
    fi
    ids=$(printf '%s\n' "$scan" | git -C "$repo_dir" patch-id --stable 2>/dev/null) || ids=""
    if grep -q "^$cum " <<<"$ids"; then
        _BRANCH_CUMULATIVE_REASON="absorbed"
        return 0
    fi
    _BRANCH_CUMULATIVE_REASON="not_found"
    return 1
}

# ─────────────────────────────────────────────────────────────────────────────
# _branch_reuse_verdict — cette branche porte-t-elle un travail EN COURS ?
#
# mika#2976. Trois `REBASE_CONFLICT` mesurés en huit jours — mika#1727 le
# 2026-10-23, mika#2968 deux fois le 2026-10-30 — pour une seule racine : le nom
# de branche est DÉRIVÉ du ticket (`scripts/derive-branch-name`), donc le groom
# d'un vol 2 dérive le nom du vol 1 et le dispatch reprend une branche DÉJÀ
# ATTERRIE. Son contenu est dans `main` par squash, la porte de rebase le rejoue,
# et elle bute. Le groom s'arrête sans plan et sans PR.
#
# Il existe déjà un mécanisme qui finit par assainir cet état :
# `worktree_reaper` (mika#2420) retire le worktree d'une PR terminale et
# supprime la branche locale avec. Mais il est PÉRIODIQUE (`0 */10 * * * *`,
# grâce de 900 s après `closedAt`) là où le dispatch est ÉVÉNEMENTIEL, et le
# vainqueur de la course décide de la base : le reflog du 2026-10-30 à 14:55:19Z
# — « branch: Created from origin/main » — est la signature d'un tick arrivé
# 2 h 32 après le merge. Les trois cas mesurés tombent tous dans cette fenêtre.
# D'où cette porte : poser la MÊME question au moment du dispatch,
# synchroniquement, sur la branche qu'il est sur le point de reprendre. Les deux
# ne se recouvrent pas — le faucheur libère du disque sur une population
# SCANNÉE, cette porte décide d'une base sur une branche NOMMÉE par le dispatch
# en cours.
#
# ── P1 — le verdict des PR, FORMULÉ EN NÉGATIF ───────────────────────────────
# « aucune PR ouverte », jamais « il existe une PR mergée ». Deux PR peuvent
# partager un `headRefName` (une fermée, une rouverte), et le terme positif
# déclarerait périmée une branche dont une PR est ouverte. C'est exactement le
# raisonnement du terme T4 de `worktree_reaper.rs`, formulé en négatif pour cette
# raison-là, et il se transporte parce que la population est la même.
#
# « AUCUNE PR » vaut `live`, DÉLIBÉRÉMENT. C'est la population d'une branche de
# groom poussée avec son plan et pas encore implémentée — `pr_unknown` chez le
# faucheur, qu'il conserve aussi. La traiter comme périmée détruirait le plan
# d'un vol qui attend son dispatch d'implémentation : c'est le faux positif le
# plus coûteux de tout ce ticket.
#
# ── P2 — la containment par PATCH-ID, qui est l'AC3 ──────────────────────────
# P1 ne suffit pas : une PR mergée n'implique pas que TOUT ce que porte la
# branche est dans `main`. Un commit poussé après l'approbation, ou le résidu
# d'un `wip()` de la chaîne de secours, y vit encore.
#
# L'idiome est celui que la maison a déjà (`_check_duplicate_commits`, mika#784) :
# `log --cherry-mark --right-only origin/main...<tip>` compare par PATCH-ID, donc
# un commit absorbé par un squash sort avec la marque `=` et un commit réellement
# neuf avec `>`. C'est précisément ce que `rev-list --count` ne sait pas faire, et
# c'est l'origine du défaut : la porte de rebase compte des COMMITS là où il faut
# compter des PATCHS.
#
# Les DEUX refs sont lues — `refs/heads/$branch` et `refs/remotes/origin/$branch`
# — et l'union des `>` est retenue. Le troisième cas du ticket est exactement
# celui-là : la ref locale `origin/…` pointait sur `6069e503` que le distant ne
# portait plus. Une seule ref lue aurait manqué la moitié de la population.
#
# ── `undetermined` retombe sur le comportement d'aujourd'hui, et le DIT ──────
# Le faucheur fail-safe vers « conserver » parce qu'une suppression fautive ne se
# répare pas. Ici la direction sûre est INVERSE, et l'inversion est raisonnée :
# cette porte RÉINITIALISE une branche. Une non-mesure qui conduirait à
# réinitialiser détruirait du travail ; une non-mesure qui conduit à reprendre
# reproduit le `REBASE_CONFLICT` d'aujourd'hui, c'est-à-dire un échec bruyant,
# borné, et déjà outillé. Donc : non-mesure ⇒ reprise, comportement inchangé, et
# une ligne de journal qui NOMME la non-mesure — un repli silencieux se lirait
# comme une mesure (motif mika#2304). Le régime attendu de cette population est
# vide, et elle est comptée séparément pour que « la porte ne mord sur rien » et
# « la porte ne mesure rien » n'impriment pas les mêmes octets.
#
# Args : $1 repo_dir, $2 repo (basename), $3 branch
#
# Écrit UN jeton sur stdout : live | spent | unmerged_work | undetermined.
# Un jeton plutôt qu'un code de retour à quatre valeurs : un `rc` à quatre
# valeurs force chaque appelant à réécrire la table, et `_remote_branch_exists`
# montre déjà le coût d'une troisième valeur mal lue.
#
# Pose quatre globales pour la ligne de journal et pour la halte de l'AC3 —
# forme déjà pratiquée par `_pilot_max_turns`/`_PILOT_MAX_TURNS` ; parser une
# sortie composite serait un lecteur de plus à écrire et à faire dériver :
#   _BRANCH_REUSE_PR       — `#<n> <STATE>` (jusqu'à trois), ou `none`
#   _BRANCH_REUSE_UNMERGED — le compte de `>`
#   _BRANCH_REUSE_COMMITS  — `<sha> <sujet>` par ligne (la liste de l'AC3)
#   _BRANCH_REUSE_TIPS     — les refs effectivement lues
#   _BRANCH_REUSE_VERDICT  — le jeton, pour un appelant qui ne peut pas capturer
#   _BRANCH_REUSE_CONTAINMENT — l'étage qui a conclu (vol 2, plan § 4) :
#                            per_commit | cumulative | work | unmeasured | none
#   _BRANCH_REUSE_REASON   — la raison d'E2 sur un tip en péril
#   _BRANCH_REUSE_CURRENT  — le compte de commits postérieurs au merge (AC8),
#                            `unmeasured` si l'instant est illisible, `none` hors P2
#   _BRANCH_REUSE_STALE    — la ref de suivi écartée comme périmée (AC9), ou `none`
#
# `_branch_reuse_emit <jeton>` — le jeton part sur stdout ET dans
# `_BRANCH_REUSE_VERDICT`. Les deux, parce qu'ils servent deux lecteurs : un
# appelant direct lit stdout, mais `_branch_reuse_gate` doit lire les quatre
# AUTRES globales dans la même portée, donc sans `$( )`. Un `$( )` les
# ramènerait à leurs défauts et la ligne de l'AC4 dirait `pr=none unmerged=0
# tips=none` sur toute la population — un instrument qui mesure sa propre valeur
# par défaut, et un zéro qui serait l'absence de mesure plutôt que la présence de
# sûreté (mika#2272).
_branch_reuse_emit() {
    _BRANCH_REUSE_VERDICT="${1-}"
    printf '%s\n' "${1-}"
}

_branch_reuse_verdict() {
    local repo_dir="${1-}" repo="${2-}" branch="${3-}"

    _BRANCH_REUSE_PR="none"
    _BRANCH_REUSE_UNMERGED="0"
    _BRANCH_REUSE_COMMITS=""
    _BRANCH_REUSE_TIPS="none"
    _BRANCH_REUSE_VERDICT=""
    _BRANCH_REUSE_CONTAINMENT="none"
    _BRANCH_REUSE_REASON=""
    _BRANCH_REUSE_CURRENT="none"
    _BRANCH_REUSE_STALE="none"

    if [ -z "$repo_dir" ] || [ -z "$repo" ] || [ -z "$branch" ]; then
        _branch_reuse_emit undetermined
        return 0
    fi

    # --- P1 : le verdict des PR -------------------------------------------
    local pr_json=""
    pr_json=$(gh pr list --head "$branch" --repo "senara-solutions/$repo" --state all \
        --json number,state,mergedAt,closedAt --limit 20 2>/dev/null) || {
        _branch_reuse_emit undetermined
        return 0
    }

    # `jq` muet est une NON-MESURE, pas « aucune PR ». Les confondre ferait dire
    # `live` sur une sortie illisible en l'habillant du verdict nominal — la
    # même faute que mika#2304, une cellule plus loin.
    local pr_count=""
    pr_count=$(printf '%s' "$pr_json" | jq -r 'length' 2>/dev/null) || pr_count=""
    case "$pr_count" in ''|*[!0-9]*) _branch_reuse_emit undetermined; return 0 ;; esac

    if [ "$pr_count" = "0" ]; then
        _branch_reuse_emit live
        return 0
    fi

    _BRANCH_REUSE_PR=$(printf '%s' "$pr_json" \
        | jq -r '.[] | "#\(.number) \(.state)"' 2>/dev/null \
        | head -3 | tr '\n' ',' | sed 's/,$//')
    [ -n "$_BRANCH_REUSE_PR" ] || _BRANCH_REUSE_PR="unreadable"

    local open_count=""
    open_count=$(printf '%s' "$pr_json" \
        | jq -r '[.[] | select(.state == "OPEN")] | length' 2>/dev/null) || open_count=""
    case "$open_count" in ''|*[!0-9]*) _branch_reuse_emit undetermined; return 0 ;; esac
    if [ "$open_count" != "0" ]; then
        _branch_reuse_emit live
        return 0
    fi

    # --- P1 bis : l'instant de fermeture de la dernière PR terminale ------
    #
    # mika#2976 AC8 (plan § 13.2). Un commit daté APRÈS cet instant est le vol
    # COURANT — le plan que le groom vient de frapper sur une branche recréée
    # depuis `main` — et pas un travail laissé derrière. Sans cette partition,
    # tout dispatch de dev-pilot d'un vol suivant s'arrête sur son propre plan
    # (relevé du 2026-10-31, dev-pilot 0be4647a, plan 0c9203aaf, #2985).
    #
    # La date et non la topologie : la tête mergée n'est pas un ancêtre d'une
    # branche recréée depuis `main`, et un commit local jamais poussé avant le
    # merge DESCEND de cette tête. Seule la date sépare ces deux populations.
    # Les deux sens d'erreur sont sûrs : un antérieur réécrit par un rebase
    # (date neuve) conduit à `live`, donc à la reprise, jamais à une
    # réinitialisation ; un postérieur mal daté passe par E1 et E2, qui
    # l'arrêtent s'il est absent de `main`.
    #
    # Instant illisible ⇒ AUCUN commit n'est postérieur : tout passe par E1/E2,
    # le comportement d'avant l'AC8, qui arrête plutôt que de réinitialiser. La
    # ligne le dit (`current=unmeasured`).
    local closed_at=""
    closed_at=$(printf '%s' "$pr_json" \
        | jq -r '[.[] | (.mergedAt // .closedAt) | select(. != null and . != "") | fromdateiso8601] | max // empty' \
        2>/dev/null) || closed_at=""
    case "$closed_at" in
        ''|*[!0-9]*) closed_at=""; _BRANCH_REUSE_CURRENT="unmeasured" ;;
        *)           _BRANCH_REUSE_CURRENT="0" ;;
    esac

    # --- P2 : la containment par patch-id, sur les DEUX refs --------------
    local tips="" ref sha remote_rc
    for ref in "refs/heads/$branch" "refs/remotes/origin/$branch"; do
        sha=$(git -C "$repo_dir" rev-parse --verify --quiet "$ref" 2>/dev/null) || sha=""
        [ -n "$sha" ] || continue
        # mika#2976 AC9 (plan § 13.3). Un `git fetch` sans `--prune` ne retire
        # jamais une ref de suivi : restée sur l'ancienne tête après la
        # suppression de la branche sur origin, elle suffisait à faire buter la
        # porte. Le distant tranche, par le lecteur unique de mika#2626. Rc 1
        # (il répond « absente ») : la ref est périmée, elle n'est pas lue, et la
        # ligne la nomme. Rc 2 (il ne répond pas) : elle est lue comme avant, ce
        # qui ne peut qu'arrêter — jamais réinitialiser sur une ignorance.
        if [ "$ref" = "refs/remotes/origin/$branch" ]; then
            remote_rc=0
            _remote_branch_exists "$repo_dir" "$branch" || remote_rc=$?
            if [ "$remote_rc" = "1" ]; then
                _BRANCH_REUSE_STALE="$ref"
                continue
            fi
        fi
        # Les deux refs coïncident dans le cas nominal : une seule lecture
        # suffit alors, et `_BRANCH_REUSE_TIPS` ne nomme que ce qui a été lu.
        case " $tips " in *" $sha "*) continue ;; esac
        tips="${tips}${tips:+ }$sha"
        case "$_BRANCH_REUSE_TIPS" in
            none) _BRANCH_REUSE_TIPS="$ref" ;;
            *)    _BRANCH_REUSE_TIPS="$_BRANCH_REUSE_TIPS,$ref" ;;
        esac
    done

    # Aucune ref : la branche n'existe ni en local ni sur le distant. Il n'y a
    # rien à reprendre, donc rien à réinitialiser — le chemin nominal crée déjà
    # `-b $branch origin/main`. `live` est ici un NO-OP, pas un verdict de
    # travail en cours.
    if [ -z "$tips" ]; then
        _branch_reuse_emit live
        return 0
    fi

    # Par tip : chaque commit absent de `main` est postérieur (vol courant,
    # écarté du jugement) ou antérieur. Les antérieurs passent l'escalier du
    # plan § 3 : E1 (aucun `>` parmi eux) puis E2 (leur patch CUMULÉ retrouvé
    # sur `main`, ce qu'un squash de plusieurs commits exige). Le jeton de
    # containment d'un tip dit quel étage a conclu, ou pourquoi aucun.
    local unmerged_lines="" tip log_out right read_failed=0 posterior_shas=""
    local mark csha ct subj anterior_n anterior_top anterior_count tip_token
    local has_work=0 has_unmeasured=0 has_cumulative=0 has_per_commit=0
    for tip in $tips; do
        log_out=""
        if ! log_out=$(git -C "$repo_dir" log --cherry-mark --right-only --topo-order \
                --format='%m %H %ct %s' "origin/main...$tip" 2>/dev/null); then
            read_failed=1
            break
        fi
        right=""; anterior_n=0; anterior_top=""
        while IFS=' ' read -r mark csha ct subj; do
            [ -n "$csha" ] || continue
            if [ -n "$closed_at" ] && [ "$ct" -gt "$closed_at" ] 2>/dev/null; then
                case " $posterior_shas " in
                    *" $csha "*) ;;
                    *) posterior_shas="${posterior_shas}${posterior_shas:+ }$csha" ;;
                esac
                continue
            fi
            anterior_n=$((anterior_n + 1))
            # `--topo-order` rend les enfants avant les parents : le premier
            # antérieur lu est le plus haut.
            [ -n "$anterior_top" ] || anterior_top="$csha"
            if [ "$mark" = ">" ]; then
                right="${right}${right:+
}${csha} ${subj}"
            fi
        done <<<"$log_out"

        if [ -z "$right" ]; then
            tip_token="per_commit"
        else
            # E2 ne mesure que les antérieurs, donc leur patch cumulé doit être
            # exactement `origin/main..$anterior_top`. Un postérieur entrelacé
            # dessous le fausserait : c'est une non-mesure, pas une absorption.
            anterior_count=$(git -C "$repo_dir" rev-list --count "origin/main..$anterior_top" 2>/dev/null) || anterior_count=""
            if [ "$anterior_count" != "$anterior_n" ]; then
                _BRANCH_CUMULATIVE_REASON="interleaved_flight"
                tip_token="unmeasured"
            elif _branch_cumulative_absorbed "$repo_dir" "$anterior_top"; then
                tip_token="cumulative"
            elif [ "${_BRANCH_CUMULATIVE_REASON:-}" = "not_found" ]; then
                tip_token="work"
            else
                tip_token="unmeasured"
            fi
        fi

        case "$tip_token" in
            per_commit) has_per_commit=1 ;;
            cumulative) has_cumulative=1 ;;
            work|unmeasured)
                if [ "$tip_token" = "work" ]; then has_work=1; else has_unmeasured=1; fi
                _BRANCH_REUSE_REASON="${_BRANCH_CUMULATIVE_REASON:-unknown}"
                unmerged_lines="${unmerged_lines}${unmerged_lines:+
}${right}"
                ;;
        esac
    done
    if [ "$read_failed" = "1" ]; then
        _branch_reuse_emit undetermined
        return 0
    fi

    # Le jeton global est le plus informatif des jetons de tip : un seul tip en
    # péril décide du verdict, donc il décide aussi du mot qui le nomme.
    if [ "$has_work" = "1" ]; then _BRANCH_REUSE_CONTAINMENT="work"
    elif [ "$has_unmeasured" = "1" ]; then _BRANCH_REUSE_CONTAINMENT="unmeasured"
    elif [ "$has_cumulative" = "1" ]; then _BRANCH_REUSE_CONTAINMENT="cumulative"
    elif [ "$has_per_commit" = "1" ]; then _BRANCH_REUSE_CONTAINMENT="per_commit"
    fi

    if [ "$_BRANCH_REUSE_CURRENT" != "unmeasured" ] && [ -n "$posterior_shas" ]; then
        _BRANCH_REUSE_CURRENT=$(printf '%s\n' $posterior_shas | grep -c . || true)
    fi

    # L'union des antérieurs en péril des deux refs, dédupliquée PAR SHA et dans
    # l'ordre de lecture : une ref qui porte la moitié de la population ne doit
    # pas doubler le compte de l'autre.
    if [ -n "$unmerged_lines" ]; then
        unmerged_lines=$(printf '%s\n' "$unmerged_lines" | awk '!seen[$1]++')
    fi

    local unmerged_count=0
    if [ -n "$unmerged_lines" ]; then
        unmerged_count=$(printf '%s\n' "$unmerged_lines" | grep -c . || true)
    fi
    _BRANCH_REUSE_UNMERGED="$unmerged_count"
    _BRANCH_REUSE_COMMITS="$unmerged_lines"

    if [ "$unmerged_count" -gt 0 ]; then
        _branch_reuse_emit unmerged_work
        return 0
    fi
    # Tout l'antérieur est dans `main`. S'il reste un postérieur, la branche
    # porte le vol courant : elle se reprend telle quelle, et surtout ne se
    # réinitialise pas — ce serait détruire le plan du groom (AC8).
    if [ -n "$posterior_shas" ]; then
        _branch_reuse_emit live
        return 0
    fi
    _branch_reuse_emit spent
    return 0
}

# ─────────────────────────────────────────────────────────────────────────────
# _reset_spent_branch — la branche périmée repart de `origin/main`
#
# mika#2976, § 4 du plan. RÉINITIALISER et non renommer : le nom de branche est
# DÉRIVÉ de (titre, numéro, labels, callout) par `scripts/derive-branch-name`, il
# n'est pas choisi. Un nom distinct pour le vol 2 demanderait un suffixe que la
# dérivation ne produit pas, et il casserait l'invariant inter-fichiers
# `worktree_path_slug == sanitize(branch_ref)` que `derive-worktree-path` tient.
#
# Le worktree part AVANT la branche, et par `_stash_and_remove_worktree` : git
# refuse `branch -f` sur une branche checked out, et le non-commité du worktree
# d'un vol mergé est stashé sous un nom horodaté avant retrait. Le `recover_in`
# est `$worktree_dir` lui-même — le worktree CANONIQUE, celui que le dispatch
# recrée juste après à la même place, jamais le checkout principal (mika#2449).
#
# Rend non-zéro sur le refus de la garde mika#1943 comme sur celui de git, et
# n'écrit alors rien de plus : l'appelant retombe sur la reprise d'aujourd'hui,
# donc sur le `REBASE_CONFLICT` d'aujourd'hui. Bruyant plutôt que destructeur,
# la même asymétrie que partout ailleurs dans cette porte.
_reset_spent_branch() {
    local repo_dir="${1-}" worktree_dir="${2-}" branch="${3-}"

    if [ -z "$repo_dir" ] || [ -z "$worktree_dir" ] || [ -z "$branch" ]; then
        echo "[dispatch-lib] branch_reset_refused: empty argument (repo_dir=${repo_dir:-<empty>} worktree=${worktree_dir:-<empty>} branch=${branch:-<empty>}) — mika#1943" >&2
        return 1
    fi

    if ! _stash_and_remove_worktree "$repo_dir" "$worktree_dir" "$worktree_dir" "$branch" set_up_worktree_spent; then
        echo "[dispatch-lib] branch_reset_refused: removal guard declined $worktree_dir (mika#1943)" >&2
        return 1
    fi

    # `branch -f` et non un `-D` suivi d'un `-b` : un seul geste, aucune fenêtre
    # où la branche n'existe plus, et un échec propre si quelque chose la tient
    # encore ailleurs — c'est ce refus qui porte le prix nommé au site d'appel.
    local reset_err
    reset_err=$(git -C "$repo_dir" branch -f "$branch" origin/main 2>&1) || {
        echo "[dispatch-lib] branch_reset_refused: git declined 'branch -f $branch origin/main': ${reset_err:-<empty>}" >&2
        return 1
    }
    echo "[dispatch-lib] branch_reset: $branch -> origin/main ($(git -C "$repo_dir" rev-parse --short origin/main 2>/dev/null || echo '<unknown>'))" >&2
    return 0
}

# ─────────────────────────────────────────────────────────────────────────────
# _branch_reuse_gate — le verdict, l'action, et UNE ligne greppable
#
# mika#2976. Site unique de la correspondance verdict → action, et de la ligne
# d'observabilité qui est l'instrument de l'AC4. Séparée de `_set_up_worktree`
# pour une raison de fond et non de style : la décision est testable en appel
# direct, sur un vrai dépôt, alors que `_set_up_worktree` exige le binaire
# `mika`, `derive-branch-name`, `gh issue view` et un siège de ticket. Un test
# qui rejouerait la correspondance au lieu de l'exécuter ne mesurerait que
# lui-même.
#
# `verdict` et `action` sont DEUX champs et non un. Ils coïncident aujourd'hui
# sauf dans deux cas : `undetermined` (verdict non mesuré, action de reprise) et
# un refus de la garde mika#1943 (verdict `spent`, action de reprise). Les
# fusionner rendrait ces deux-là indistinguables de la reprise nominale, qui est
# précisément la population dont l'AC4 veut le compte.
#
# Une seule clé pour tous les aboutissements, sur le modèle littéral de
# `rebase_gate` et pour la raison que son commentaire énonce : la question que la
# porte ne peut pas trancher de son côté — la boucle reprend-elle encore quelque
# chose, ou la porte est-elle devenue si stricte que plus rien ne reprend ? —
# exige un nombre.
#
# Args : $1 repo_dir, $2 repo, $3 branch, $4 worktree_dir, $5 issue_num
# Pose `BRANCH_SPENT` (1 ssi la branche a été réinitialisée) et, sur la
# population AC3, `RESULT`.
# Rend 0 si le dispatch continue, 1 s'il doit s'arrêter (halte AC3).
_branch_reuse_gate() {
    local repo_dir="${1-}" repo="${2-}" branch="${3-}" worktree_dir="${4-}" issue_num="${5-}"
    local verdict action

    BRANCH_SPENT=0
    # SANS `$( )` : la mesure pose cinq globales et un sous-shell n'en laisserait
    # sortir aucune. Le jeton se lit donc dans `_BRANCH_REUSE_VERDICT`, et stdout
    # — le contrat de la fonction pour un appelant direct — est écarté ici.
    _BRANCH_REUSE_VERDICT=""
    _branch_reuse_verdict "$repo_dir" "$repo" "$branch" >/dev/null
    verdict="${_BRANCH_REUSE_VERDICT:-}"

    case "$verdict" in
        live)
            action="reuse"
            ;;
        spent)
            if _reset_spent_branch "$repo_dir" "$worktree_dir" "$branch"; then
                BRANCH_SPENT=1
                action="reset"
            else
                # Le refus est déjà journalisé par la réinitialisation, avec son
                # motif. Il devient ici une `action` DISTINCTE de `reuse` : les
                # fondre rendrait ce cas indiscernable de la reprise nominale, qui
                # est précisément la population dont l'AC4 veut le compte, et un
                # `action=reuse` sur un verdict `spent` se lirait comme une
                # décision alors que c'est un repli (mika#2304).
                action="reuse_reset_refused"
            fi
            ;;
        unmerged_work)
            action="halt"
            ;;
        *)
            # Un jeton inattendu est une NON-MESURE, pas une reprise nominale :
            # le bras large est fermé vers `undetermined` plutôt que vers
            # `reuse`, sans quoi un futur jeton mal orthographié compterait dans
            # la population de l'AC4 comme une reprise voulue.
            verdict="undetermined"
            action="reuse_unmeasured"
            ;;
    esac

    echo "[dispatch-lib] branch_reuse_gate: branch=${branch} verdict=${verdict} pr=${_BRANCH_REUSE_PR:-none} unmerged=${_BRANCH_REUSE_UNMERGED:-0} tips=${_BRANCH_REUSE_TIPS:-none} containment=${_BRANCH_REUSE_CONTAINMENT:-none} current=${_BRANCH_REUSE_CURRENT:-none} stale=${_BRANCH_REUSE_STALE:-none} action=${action}" >&2

    # --- La halte de l'AC3 ------------------------------------------------
    #
    # UN STATUT NEUF, et pas un `REBASE_CONFLICT` de plus : deux populations sous
    # un même nom de statut ne sont pas soustrayables (mika#2205), et c'est
    # exactement le compte que l'AC4 veut lire. Le relevé d'aujourd'hui ne
    # saurait pas distinguer un conflit de rebase légitime d'une branche à
    # travail en péril si les deux sortaient sous le même jeton.
    #
    # Les commits sont NOMMÉS, pas seulement comptés : c'est ce que l'opérateur
    # lira pour les récupérer, et un compte sans sha ne se récupère pas. La
    # phrase sur l'effet est vraie par le PLACEMENT du site d'appel, en amont du
    # nettoyage du relic — c'est la contrainte que ce placement achète.
    if [ "$action" = "halt" ]; then
        RESULT="STATUS=BRANCH_HAS_UNMERGED_WORK
Branch ${branch} carries ${_BRANCH_REUSE_UNMERGED:-?} commit(s) that origin/main contains neither commit-by-commit nor in a squashed patch (${_BRANCH_REUSE_REASON:-unknown}), while its PRs are all terminal (${_BRANCH_REUSE_PR:-none}).
Commits dated after the last PR closed (current flight, not judged): ${_BRANCH_REUSE_CURRENT:-none}.
Unmerged commits:
${_BRANCH_REUSE_COMMITS:-<none>}
Nothing was reset, nothing was removed, nothing was stashed.
Resolve manually before re-dispatching ${repo}#${issue_num}."
        return 1
    fi

    return 0
}

# ─────────────────────────────────────────────────────────────────────────────
# _is_scaffold_path — ce chemin est-il de l'échafaudage possédé par dispatch-lib ?
#
# mika#2144. SITE UNIQUE des quatre motifs. mika#2157 (R3) écrivait déjà, dans ce
# fichier, que les deux autorités existantes « peuvent diverger ; quand vous
# ajoutez un chemin ici, ajoutez-le au classificateur aussi ». En ajouter une
# TROISIÈME orthographe sans lecteur unique serait cette dette écrite une fois de
# plus, par un ticket dont le sujet est précisément le coût d'un correctif qu'il
# faut refaire.
#
# La liste est celle du Tier 2 de `_clean_worktree_for_rebase` — les quatre
# chemins qu'il remet à HEAD — et PAS la formulation large du ticket mika#2144,
# qui écrit « `.claude/` ». Le Tier 2 ne possède pas `.claude/` en entier :
# `.claude/settings.json` et `.claude/claude-pilot.json` sont TRACKÉS, du contenu
# réel du dépôt. Les classer « échafaudage » ferait qu'une modification de la
# configuration du dépôt cesserait d'être stashée — une perte silencieuse
# introduite par un ticket qui prétend protéger le filet (mika#2144 R5).
#
# Un motif en `<dir>/*` couvre les deux formes que ses deux lecteurs produisent :
# `git diff --name-only` ne rend jamais qu'un fichier (`docs/plans/x.md`), tandis
# que `git status --porcelain` condense un répertoire entièrement untracked en
# `docs/plans/` — et `*` matche la chaîne vide dans un `case`. Un `.claude/`
# entièrement untracked, lui, remonte comme `.claude/` et ne matche AUCUN motif :
# il est donc classé travail et stashé, ce qui est la réponse voulue par R5.
#
# Args: $1 — un chemin relatif à la racine du dépôt.
# Rend : 0 si échafaudage, en posant `_SCAFFOLD_PATH_CLASS` (la classe, pour la
#          ligne d'observabilité de l'appelant) ; 1 sinon, classe vidée.
_is_scaffold_path() {
    case "${1-}" in
        .claude/groom-verdict-trail.log) _SCAFFOLD_PATH_CLASS=trail;    return 0 ;;
        .claude/commands/*)              _SCAFFOLD_PATH_CLASS=commands; return 0 ;;
        .iterate/*)                      _SCAFFOLD_PATH_CLASS=iterate;  return 0 ;;
        docs/plans/*)                    _SCAFFOLD_PATH_CLASS=plans;    return 0 ;;
    esac
    _SCAFFOLD_PATH_CLASS=""
    return 1
}

# ─────────────────────────────────────────────────────────────────────────────
# _residue_is_scaffold_only — le résidu sale est-il ENTIÈREMENT de l'échafaudage ?
#
# mika#2144. Le Tier 3 de `_clean_worktree_for_rebase` se décrit comme un filet
# pour du résidu « genuinely-unexpected ». Mesuré le 2026-09-02 : 136 des 152
# stashes lisibles du dépôt ne touchaient QUE de l'échafaudage, soit 8,5 stashes
# de bruit pour 1 stash à examiner. Un message de récupération émis 136 fois pour
# rien apprend à tout le monde à l'ignorer et enterre les 16 vrais.
#
# Le trou est étroit et il est entièrement dans les UNTRACKED : le Tier 2 remet
# ses quatre chemins à HEAD, et `git checkout HEAD -- docs/plans/` restaure les
# entrées CONNUES de l'arbre sans jamais supprimer un untracked (comportement
# git). Donc un pilote de groom qui écrit son plan et meurt avant de committer
# (signature mika#2141) laisse un `?? docs/plans/…-plan.md` que le Tier 2 ne peut
# pas mordre. Les 11 stashes du seul 2026-09-01 sont de cette forme.
#
# Ce prédicat DÉCIDE, il ne nettoie pas : `reset --hard` + `clean -fd` tournent
# déjà dans les deux cas, donc le nettoyage est inchangé et seule l'émission du
# stash bouge. C'est la lettre d'AC1 et la conception la plus petite.
#
# `core.quotePath=false` + `-z` est PORTEUR, pas de l'hygiène, et la raison est
# déjà écrite sur `_rescue_diff_carries_work` : sous le défaut de git, tout chemin
# portant un octet non-ASCII revient entre guillemets avec des échappements
# octaux — `"docs/plans/\303\251tude-plan.md"` — qui ne matche aucun motif et
# serait classé « travail ». Ce dépôt écrit ses plans en français tous les jours :
# c'est précisément la population visée. (Substitution de PROCESSUS et jamais
# `$(...)` : bash supprime les octets NUL dans une substitution de commande, ce
# qui recollerait tous les chemins en un seul blob non matché.)
#
# Deux détails du format `--porcelain` qu'un classificateur naïf rate :
#   * chaque enregistrement commence par DEUX caractères de statut plus une
#     espace (`?? `, ` M `, `A  `) : le chemin est à l'OFFSET 3. Sans ce retrait,
#     aucun motif ne matche jamais et la fonction est inerte tout en ayant l'air
#     correcte — c'est la halte 1 de la sonde S1 ;
#   * un renommage (`R`) émet en `-z` DEUX enregistrements NUL-séparés,
#     destination puis origine, et l'origine n'a PAS de préfixe de statut. Les
#     deux doivent être classés, et le résidu n'est « entièrement échafaudage »
#     que si les deux le sont : un renommage qui sort un fichier de `docs/plans/`
#     vers un chemin de code doit stasher.
#
# FAIL-CLOSED VERS LE STASH. Statut illisible, `$wt` vide ou non-worktree, zéro
# chemin lu alors que l'appelant a mesuré un arbre sale, enregistrement trop
# court pour porter un chemin : on stashe. L'asymétrie est celle d'AC2 — un stash
# de trop coûte une ligne de bruit dans une pile ; un stash manquant coûte le
# travail d'un pilote mort, IRRÉVERSIBLEMENT, puisque le `clean -fd` qui suit
# supprime le résidu de toute façon. Cette polarité est l'INVERSE de celle du
# voisin `_rescue_touches_tracked_tree` (fail-open) et la MÊME que celle de
# `_rescue_diff_carries_work` (fail-closed) ; chaque prédicat énonce sa raison à
# son propre site, faute de quoi un relecteur « harmonise » celui qu'il déplace.
#
# Args: $1 — worktree dir.
# Rend : 0 quand tout le résidu est de l'échafaudage, en posant
#          `RESIDUE_SCAFFOLD_PATH_COUNT` et `RESIDUE_SCAFFOLD_CLASSES` pour la
#          ligne d'observabilité de l'appelant ; 1 dans TOUS les autres cas.
_residue_is_scaffold_only() {
    local wt="${1-}" rec path xy classes="" count=0 expect_origin=0
    # `_SCAFFOLD_PATH_CLASS` est le canal de retour INTERNE de `_is_scaffold_path`,
    # pas une sortie de cette fonction. Le tenir local l'empêche de fuir dans
    # l'environnement du shell de dispatch : la portée dynamique de bash fait que
    # la fonction appelée écrit bien cette instance-ci, restaurée en sortie. Les
    # deux `RESIDUE_*` ci-dessous, eux, SONT la sortie et restent globaux — même
    # contrat que `RESUME_CLEANUP_STASH`.
    local _SCAFFOLD_PATH_CLASS=""
    RESIDUE_SCAFFOLD_PATH_COUNT=0
    RESIDUE_SCAFFOLD_CLASSES=""

    # Même garde, même raison, que `_clean_worktree_for_rebase` : `git -C ""`
    # opère silencieusement sur le CWD du processus de dispatch — un checkout
    # vivant — donc un `$wt` vide mesurerait le MAUVAIS arbre. Ici l'erreur
    # coûteuse est de ne pas stasher : fail closed.
    if [ -z "$wt" ] || ! git -C "$wt" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        return 1
    fi

    while IFS= read -r -d '' rec; do
        [ -n "$rec" ] || continue
        if [ "$expect_origin" = "1" ]; then
            # L'origine d'un renommage/copie : l'enregistrement est le chemin nu.
            path="$rec"
            expect_origin=0
        else
            # `XY ` puis le chemin. Un enregistrement plus court que 4 octets ne
            # peut pas porter de chemin : on ne sait pas classer → fail closed.
            [ "${#rec}" -ge 4 ] || return 1
            xy="${rec:0:2}"
            path="${rec:3}"
            case "$xy" in *R*|*C*) expect_origin=1 ;; esac
        fi
        [ -n "$path" ] || return 1
        _is_scaffold_path "$path" || return 1
        count=$((count + 1))
        case ",${classes}," in
            *",${_SCAFFOLD_PATH_CLASS},"*) ;;
            *) classes="${classes:+${classes},}${_SCAFFOLD_PATH_CLASS}" ;;
        esac
    done < <(git -C "$wt" -c core.quotePath=false status --porcelain -z 2>/dev/null)

    # Zéro chemin lu alors que l'appelant vient de mesurer un arbre sale : le
    # statut n'a pas pu être relu (dépôt cassé, git en échec). Un `return 0` ici
    # serait un fail-OPEN sur une mesure absente — la direction qu'AC2 interdit.
    [ "$count" -gt 0 ] || return 1

    RESIDUE_SCAFFOLD_PATH_COUNT="$count"
    RESIDUE_SCAFFOLD_CLASSES="$classes"
    return 0
}

# mika#1414: Pre-rebase worktree cleanup for the resume path.
#
# On a resume dispatch _set_up_worktree() reuses an existing worktree, then
# rebases it onto origin/main. `git rebase` refuses to run on a dirty tree
# (`error: cannot rebase: You have unstaged changes` → STATUS=REBASE_CONFLICT
# with `Rebase failure mode: other`, no real conflict), re-blocking the task
# with no recovery path (confirmed n=2 on 2026-06-05: mika#1255, mika#1381).
# This helper guarantees a clean tree before the rebase, in three tiers:
#
#   1. Abort any half-finished rebase left by a killed prior dispatch — a
#      rebase-in-progress state would make the stash below fail and re-trigger
#      the exact crash this fixes.
#   2. Surgically reset dispatch-lib-owned scaffold/ephemeral paths to HEAD.
#      These are re-copied / re-derived post-rebase anyway, so resetting them
#      costs nothing and keeps them out of the operator-recovery stash. The
#      `.claude/commands/` reset covers the dominant case: `make deploy` writing
#      a stale mika.md into worktree working trees (modified TRACKED file).
#      Subsumes the mika#1301 (.iterate/, groom-verdict-trail.log) and mika#1311
#      (docs/plans/) surgical resets that previously lived inline.
#   3. Blanket fallback: if any residue survives the surgical resets it is
#      genuinely unexpected (crash leftovers, new untracked files deploy added).
#      Stash it as a safety net — capturing the IMMUTABLE stash commit SHA and
#      logging a self-contained recovery command — then hard-reset + clean so
#      the rebase precondition holds. The stash is operator-recoverable via
#      `git -C <worktree> stash list` (its message embeds the task id +
#      timestamp) — this is the durable recovery path; the stderr echo is a
#      convenience and does NOT land in /var/log/claude-pilot/<id>.stderr (that
#      file captures only the later claude-pilot subprocess stderr). `clean -fd`
#      omits -x so it never deletes gitignored worktree state (.claude/*.local.json,
#      .claude/worktrees, scheduled_tasks.lock); the .claude config files are
#      re-copied from $PLATFORM_DIR post-rebase regardless.
#
# Args: $1 = worktree dir (defaults to $WORKTREE_DIR). Reads $LOG_ID for the
# stash label. Sets RESUME_CLEANUP_STASH to the stash SHA when one is created
# (empty otherwise). Returns 1 without touching anything if $wt is not a worktree.
_clean_worktree_for_rebase() {
    local wt="${1:-$WORKTREE_DIR}"
    RESUME_CLEANUP_STASH=""

    # Guard: refuse destructive cleanup on an invalid target. `git -C ""` silently
    # operates on the dispatch process CWD (a live checkout), so an empty/unset $wt
    # would point `reset --hard` / `clean -fd` at the wrong tree. Not reachable on
    # the live path (WORKTREE_DIR is always derived first) but the helper is a
    # sourceable, destructive primitive — fail closed.
    if [ -z "$wt" ] || ! git -C "$wt" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        echo "dispatch-lib: _clean_worktree_for_rebase got an invalid worktree ('${wt}'); refusing destructive cleanup" >&2
        return 1
    fi

    # Tier 1: abort any half-finished rebase (hardening). stdout is suppressed
    # along with stderr throughout — dispatch-lib reserves stdout for the RESULT
    # payload, and `reset --hard` / `clean -fd` below print to stdout.
    git -C "$wt" rebase --abort >/dev/null 2>&1 || true

    # Tier 2: surgical resets of dispatch-lib-owned scaffold/ephemeral paths.
    #
    # mika#2157 (R3): the four resets below are one of the two authorities
    # `_rescue_diff_carries_work` transcribes into its incident-artefact list —
    # the other being the rescue commit's `git add -A` scaffold exclusions. They
    # are NOT merged: this one resets, that one classifies, and a shared
    # abstraction over two different semantics would cost more than a handful of
    # duplicated patterns.
    #
    # mika#2144: "they can drift" is now half-closed. The CLASSIFICATION of these
    # four paths has a single site, `_is_scaffold_path`, consulted by the Tier 3
    # below and by `_rescue_diff_carries_work`; a source scan refuses a second
    # declaration. These four reset COMMANDS stay a separate expression on
    # purpose — they restore to HEAD rather than classify, and folding them into
    # the classifier would change their semantics. So when you add a path here,
    # add it to `_is_scaffold_path` too (and give it a symmetric test).
    git -C "$wt" checkout -- .claude/groom-verdict-trail.log 2>/dev/null || true
    # mika#1943: `$wt` a déjà prouvé qu'il est un dépôt git (garde en tête de
    # fonction), jamais qu'il est un worktree GÉRÉ — et c'est la seconde moitié
    # qui manquait. Sur refus on saute ce reset chirurgical : le tier 3
    # ci-dessous (stash + reset) ramasse le résidu, donc le coût est borné.
    if _assert_removable_worktree_path "$wt" clean_worktree_for_rebase; then
        rm -rf "$wt/.iterate" 2>/dev/null || true
    fi
    git -C "$wt" checkout HEAD -- docs/plans/ 2>/dev/null || true
    git -C "$wt" checkout HEAD -- .claude/commands/ 2>/dev/null || true

    # Tier 3: blanket fallback for genuinely-unexpected residue.
    if [ -n "$(git -C "$wt" status --porcelain 2>/dev/null)" ]; then
        # mika#2144: le Tier 3 DÉCIDE désormais avant de stasher. Le résidu qui
        # survit aux resets du Tier 2 est « genuinely-unexpected » sur le papier ;
        # mesuré, il est neuf fois sur dix exactement l'échafaudage que le Tier 2
        # vient de traiter, mais en version UNTRACKED — que `checkout HEAD --`
        # ne peut structurellement pas supprimer. Le nettoyage ci-dessous est
        # inchangé dans les deux branches : seule l'émission du stash bouge.
        if _residue_is_scaffold_only "$wt"; then
            # L'abstention est DITE, sinon ce correctif serait exactement ce que
            # mika#2144 reproche à celui de juillet : une purge sans compteur, à
            # refaire. Régime attendu : non vide et faible — chaque ligne est un
            # stash de bruit qui n'a pas été créé. Un flot soutenu sur
            # `classes=plans` dit que mika#2141 produit encore des plans non
            # committés : c'est un RÉSULTAT, pas une panne de ce correctif.
            #
            # Nomme les CLASSES, jamais les chemins complets : un chemin de plan
            # porte le numéro du ticket et son slug, et ce n'est pas au journal de
            # les recopier. Puits : le `.stderr` par dispatch, le même que la
            # ligne de récupération ci-dessous, avec la limite héritée que la voie
            # `revise` redirige vers un `mktemp` qu'elle supprime (Signal S).
            echo "dispatch-lib: resume_cleanup_scaffold_only paths=${RESIDUE_SCAFFOLD_PATH_COUNT} classes=${RESIDUE_SCAFFOLD_CLASSES} (mika#2144)" >&2
        else
            local stash_msg
            stash_msg="dispatch-lib-resume-cleanup-${LOG_ID:-unknown}-$(date -u +%Y%m%dT%H%M%SZ)"
            if git -C "$wt" stash push --include-untracked -m "$stash_msg" >/dev/null 2>&1; then
                # Capture the IMMUTABLE stash commit SHA — stash@{0} shifts as other
                # worktrees push/pop on the shared stash stack. Use `--verify --quiet`:
                # plain `rev-parse 'stash@{0}'` on a missing ref exits non-zero but
                # echoes the literal string "stash@{0}" to stdout, which `|| true`
                # would capture as a bogus handle when `stash push` reported success
                # yet created no entry (e.g. nothing actually stashable). --verify
                # --quiet prints nothing and exits non-zero in that case → empty.
                RESUME_CLEANUP_STASH=$(git -C "$wt" rev-parse --verify --quiet 'stash@{0}' 2>/dev/null || true)
                echo "dispatch-lib: resume-cleanup stashed dirty worktree before rebase → stash ${RESUME_CLEANUP_STASH:-<unknown>} (msg: ${stash_msg}); recover with: git -C ${wt} stash apply ${RESUME_CLEANUP_STASH:-<sha>}" >&2
            else
                echo "dispatch-lib: resume-cleanup found nothing to stash or stash errored; proceeding with hard reset" >&2
            fi
        fi
        # Belt-and-suspenders: ensure a clean tree even if the stash captured
        # nothing (e.g. unmerged paths). No -x, so gitignored config survives.
        # mika#2144: hors du `if` ci-dessus, donc INCHANGÉ dans les deux branches —
        # c'est ce qui fait que ce ticket ne déplace que la décision de stasher, et
        # ce qui rend le résidu d'échafaudage définitivement perdu là où il était
        # stashé. Le prix est nommé : cette récupérabilité était fictive (une pile
        # de 163 entrées que personne ne lit, effacée en bloc sans qu'on s'en
        # aperçoive), et on l'échange contre un signal lisible.
        git -C "$wt" reset --hard HEAD >/dev/null 2>&1 || true
        git -C "$wt" clean -fd >/dev/null 2>&1 || true
    fi
}

# Seed the worktree's .claude/commands/ with the meta-repo orchestration slash
# commands the inner Claude Code session may invoke (/mika-groom-ticket,
# /mika-revise-plan, etc.). The pilot runs with `--cwd "$WORKTREE_DIR"`, and
# Claude Code discovers project commands from <cwd>/.claude/commands/, so those
# commands must physically exist there or they arrive as raw text and the LLM
# improvises (mika#1173).
#
# The naive `cp -r "$PLATFORM_DIR/.claude/commands" "$WORKTREE_DIR/.claude/"`
# this replaces caused two regressions (mika#1415), both enforced against here:
#
#   1. NEVER overwrite a command the worktree's branch already tracks. The mika
#      sub-repo ships its OWN polymorphic /mika (mika#1255) and sub-repo-scoped
#      /mika-issue; the blanket copy clobbered them back to the 260-line
#      meta-repo dispatcher — re-creating the exact pre-#1255 recursion bug on
#      every dispatch. The worktree's tracked version always wins.
#
#   2. Copied meta-only commands MUST NOT dirty `git status`. They are ephemeral
#      dispatch scaffold (dispatch-lib already excludes .claude/commands/ from
#      its rescue `git add` — mika#1288); left visible they appear as ~18
#      untracked files that break the resume rebase ("cannot rebase: You have
#      unstaged changes") — the dirty-worktree class mika#1414 defends against.
#      We shield them via the worktree's shared info/exclude so the tree stays
#      clean at the source. (Verified: the per-worktree $GIT_DIR/info/exclude is
#      NOT honored for status; the common-dir info/exclude is.)
#
# Boundary (mika#1414 coordination): this helper owns ONLY the post-rebase
# command-seed. The pre-rebase dirty-state cleanup + rebase guard (the mika#1301
# block inside _set_up_worktree) is mika#1414's surface; the two do not overlap.
#
# The exclude mechanics live in the two helpers below (mika#2548), shared with
# _seed_pilot_scratch_dir: one definition of "shield a path from git status in a
# linked worktree", not two copies free to drift.

# Print the absolute path of the COMMON-dir info/exclude for a worktree, creating
# its parent directory. A linked worktree's own $GIT_DIR/info/exclude is not
# consulted for status; the common dir's is. --path-format=absolute needs
# git >= 2.31; fall back to the bare form otherwise. Prints nothing when the
# directory is not a git worktree.
_common_exclude_file() {
    local worktree_dir=$1 common_dir
    common_dir=$(git -C "$worktree_dir" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) \
        || common_dir=$(git -C "$worktree_dir" rev-parse --git-common-dir 2>/dev/null)
    [ -n "$common_dir" ] || return 0
    mkdir -p "$common_dir/info" 2>/dev/null || true
    printf '%s\n' "$common_dir/info/exclude"
}

# Append one pattern to an exclude file, idempotently. Concurrent dispatches off
# the same sub-repo share this file; the grep/append is non-atomic, so an overlap
# may append a duplicate (inert — git collapses repeated patterns) but never
# corrupts shielding. flock was judged not worth the complexity (P3).
_append_exclude_line() {
    local exclude_file=$1 pattern=$2
    [ -n "$exclude_file" ] || return 0
    grep -qxF "$pattern" "$exclude_file" 2>/dev/null && return 0
    # Guard a pre-existing exclude file with no trailing newline, which would
    # otherwise concatenate our entry onto its last line.
    if [ -s "$exclude_file" ] && [ -n "$(tail -c1 "$exclude_file" 2>/dev/null)" ]; then
        printf '\n' >> "$exclude_file"
    fi
    printf '%s\n' "$pattern" >> "$exclude_file"
}

_seed_worktree_slash_commands() {
    local platform_dir=$1 worktree_dir=$2
    [ -d "$platform_dir/.claude/commands" ] || return 0
    mkdir -p "$worktree_dir/.claude/commands"

    local exclude_file
    exclude_file=$(_common_exclude_file "$worktree_dir")

    local src base
    for src in "$platform_dir/.claude/commands"/*.md; do
        [ -e "$src" ] || continue
        base=$(basename "$src")
        # Invariant 1: the worktree's own tracked command wins — skip the copy.
        # Name-based: today only /mika, /mika-issue, /mika-issues collide, and
        # the sub-repo version is correct for all three. If a sub-repo ever
        # tracks a meta-ONLY orchestration command name (e.g. mika-groom-ticket.md)
        # this would silently shadow it (a mika#1173 risk) — revisit with an
        # explicit must-seed set if that case ever arises.
        if git -C "$worktree_dir" ls-files --error-unmatch ".claude/commands/$base" >/dev/null 2>&1; then
            continue
        fi
        cp "$src" "$worktree_dir/.claude/commands/$base" 2>/dev/null || true
        # Invariant 2: shield the scaffold copy from git status (idempotent).
        _append_exclude_line "$exclude_file" ".claude/commands/$base"
    done
}

# mika#2548 — the pilot's scratch directory: designated, empty, invisible to git.
#
# The failure it closes, measured 2026-09-26 (task 83db3a82, ready-label
# mika#2054): the pilot built a fixture tree at the worktree root, every write
# into it was refused, it abandoned the approach and tidied up — `rmdir` refused
# twice, then `rm -rf` → `[policy:deny] … (terminal)` → session killed.
# `rm -rf` stays terminal in claude-pilot by design (cpp#205); what this repo
# owns is the place a scratch goes, so that nothing ever needs deleting:
#
#   1. It exists before the pilot starts, so there is nothing to create at an
#      improvised path.
#   2. It is shielded by the common-dir info/exclude (the mika#1415 mechanism
#      above), so a leftover never reads as a dirty worktree — no mika#1282
#      wip-rescue, no rebase refusal, never swept into a commit.
#   3. It starts EMPTY every time the worktree is prepared. Worktrees are reused
#      across iterations and resumes, and _clean_worktree_for_rebase (`git clean
#      -fd` without -x, `stash --include-untracked`) spares excluded paths; a
#      stale fixture from a previous session would otherwise push the next pilot
#      — which the prompt rule forbids to delete it — straight back to `rm -rf`.
#      The reset runs host-side, behind the mika#1943 guard, like the `.iterate`
#      reset.
#
# Not closed here, and named: the tidy-up reflex itself on an EMPTY tree (git
# never saw the founding directories) is barred on this side only by the prompt
# rule _PILOT_SCRATCH_RULE. The structural half of that belongs to the
# claude-pilot policy (make rm/rmdir under this path survivable) — follow-up.
_PILOT_SCRATCH_DIRNAME='.pilot-scratch'

_seed_pilot_scratch_dir() {
    local worktree_dir=$1 scratch exclude_file
    scratch="$worktree_dir/$_PILOT_SCRATCH_DIRNAME"
    if [ -e "$scratch" ] && _assert_removable_worktree_path "$scratch" seed_pilot_scratch_dir; then
        rm -rf "$scratch" 2>/dev/null || true
    fi
    mkdir -p "$scratch" 2>/dev/null || return 0
    exclude_file=$(_common_exclude_file "$worktree_dir")
    _append_exclude_line "$exclude_file" "$_PILOT_SCRATCH_DIRNAME/"
}

# Ce que le pilote peut faire avec `gh` dans un worktree de dispatch. CLOSE, et
# fermée par construction : tout ce qui n'est pas ici tombe sur `can_use_tool`,
# donc sur la politique de claude-pilot — qui est le seul endroit où une
# décision d'écriture GitHub doit se prendre, et le seul qui l'écrive au journal.
#
# mika#3030. Avant, le worktree recevait `Bash(gh pr:*)` / `Bash(gh issue:*)` par
# copie de l'allowlist de l'opérateur ; un joker de famille, qui court-circuite
# le callback pour TOUTE sous-commande de la famille. mika#3024 a été ouvert par
# cette porte le 03/11 à 12:46:33Z, sans qu'aucune ligne de décision soit écrite
# nulle part — ni `audit_events`, ni `server.log`, ni le transcript. Rejoué hors
# ligne contre la politique installée, le même geste rend `deny`.
#
# Le prédicat de rejet est sur la FORME (toute entrée `Bash(…)` qui contient un
# mot isolé `gh`), jamais sur une liste de commandes interdites : un filtre
# indexé sur la liste laisse passer la dixième commande que personne n'a listée.
# C'est la règle que mika#2309 a déjà écrite dans ce dépôt.
#
# Chaque entrée nomme UNE sous-commande. Jamais `gh pr:*`. Jamais `gh api` (dont
# `-X PATCH` est une écriture : 2 appels mesurés, refusés par la politique — ils
# doivent continuer à l'être ; distinguer la méthode HTTP est un prédicat qui
# appartient à `permissions.py`, pas à un motif `Bash(…)`).
#
# Aucune entrée `gh pr ready` : le contrat draft de mika (#1613, #1682, #2624)
# interdit au pilote de rendre prête une PR, parce qu'un draft peut être une
# retenue posée exprès. Les 5 appels mesurés tomberont sur la politique, ce qui
# est le lieu de cette décision.
_WORKTREE_GH_ALLOW_NARROW=(
    # Écritures du pipeline (mika#3030 AC2) — mesurées sur les transcripts.
    "Bash(gh pr create:*)"        # 189 appels / 189 vols
    "Bash(gh pr edit:*)"          #  99 appels /  85 vols — le stamp origin:loop
    # Lectures. `gh pr list` / `diff` / `checks` étaient couvertes par le joker
    # `Bash(gh pr:*)` ; les retirer sans les réinjecter ferait tomber des
    # lectures de pipeline sur la politique — un élargissement du vol par
    # accident. Aucune n'est une écriture, et chacune nomme sa sous-commande.
    "Bash(gh pr view:*)"
    "Bash(gh pr list:*)"
    "Bash(gh pr diff:*)"
    "Bash(gh pr checks:*)"
    "Bash(gh issue view:*)"
    "Bash(gh issue list:*)"
)

# mika#3030 — l'allowlist du worktree est CONSTRUITE, jamais copiée.
#
# Entrée : l'allowlist de la session de l'opérateur (hors vol, jamais modifiée).
# Sortie : la même, moins toute entrée `Bash(…)` portant un mot isolé `gh`, plus
# `_WORKTREE_GH_ALLOW_NARROW`. Les entrées non-`gh` (cargo, npm, git, `Read(…)`,
# les serveurs MCP) continuent d'arriver : ce n'est pas un rétrécissement
# général de ce que le pilote peut faire.
#
# Le repli est FAIL-CLOSED : il écrit la liste étroite SEULE et ne recopie jamais
# la source. Un repli qui copie rendrait le joker de famille — donc le défaut —
# le jour précis où le filtre n'a pas pu tourner.
#
# L'écriture passe par `$tmp` + `mv` et non par une redirection directe sur le
# destinataire : `jq` qui échoue à mi-parcours laisserait un JSON tronqué que
# Claude Code lirait comme « aucune permission », un troisième comportement ni
# filtré ni fail-closed. Le `[ -s "$tmp" ]` est la borne basse du même souci.
_seed_worktree_settings_allowlist() {
    local platform_dir=$1 worktree_dir=$2
    local src="$platform_dir/.claude/settings.local.json"
    local dst="$worktree_dir/.claude/settings.local.json"
    local narrow tmp i sep

    if [ -f "$src" ] && command -v jq >/dev/null 2>&1; then
        narrow=$(printf '%s\n' "${_WORKTREE_GH_ALLOW_NARROW[@]}" | jq -R . | jq -s -c .)
        tmp="${dst}.tmp.$$"
        if jq --argjson narrow "$narrow" '
                .permissions.allow = (
                    ((.permissions.allow // [])
                        | map(select((type == "string"
                                      and startswith("Bash(")
                                      and test("\\bgh\\b")) | not)))
                    + $narrow)
            ' "$src" > "$tmp" 2>/dev/null && [ -s "$tmp" ]; then
            mv "$tmp" "$dst"
            echo "[dispatch-lib] worktree_allowlist: mode=filtered narrow=${#_WORKTREE_GH_ALLOW_NARROW[@]}" >&2
            return 0
        fi
        rm -f "$tmp" 2>/dev/null || true
    fi

    # Repli FAIL-CLOSED (mika#3030 R5) : la liste étroite SEULE.
    {
        printf '{\n  "permissions": {\n    "allow": [\n'
        for i in "${!_WORKTREE_GH_ALLOW_NARROW[@]}"; do
            if [ "$i" -lt $(( ${#_WORKTREE_GH_ALLOW_NARROW[@]} - 1 )) ]; then sep=,; else sep=; fi
            printf '      "%s"%s\n' "${_WORKTREE_GH_ALLOW_NARROW[$i]}" "$sep"
        done
        printf '    ]\n  }\n}\n'
    } > "$dst" 2>/dev/null || true
    echo "[dispatch-lib] worktree_allowlist: mode=narrow_only narrow=${#_WORKTREE_GH_ALLOW_NARROW[@]}" >&2
}

# Set up a git worktree for the target issue's branch. Parses the repo#number
# prompt format, derives branch name and canonical worktree path, creates or
# reuses the worktree, rebases onto origin/main, and seeds slash commands.
#
# Pre-flight cleanup (mika#1472): before creating a new worktree, detects if the
# target branch is already checked out at a non-canonical path (e.g. a slashed-path
# relic from before the derive-worktree-path invariant). Stashes any dirty state
# with a descriptive name (mirroring _clean_worktree_for_rebase's discipline from
# mika#1414) and removes the relic so the worktree add can succeed on the canonical
# dashed-slug path.
#
# Dual-failure diagnostic (mika#1472): when both worktree add attempts fail, emits
# a structured worktree_setup_failed: line to stderr with per-attempt error text,
# replacing the previous silent exit-128 trap. This is the fifth dispatch-lib
# silent-failure defense — siblings: mika#1364 (force-with-lease gap), #1407
# (stale-main mis-diagnosis), #1414 (dirty-worktree on resume), #1415 (worktree-
# setup clobbers .claude/commands).
# Evidence step for the redundant-groom refusal gate (mika#2012).
#
# Prints the plan path and returns 0 ONLY when the issue body carries a canonical
# Plan callout AND that file is actually committed on the dispatch branch.
# Returns 1 in every other case.
#
# The file check — not the body grep — is the entire point. A body-only test
# would refuse grooming for a ticket whose plan was never pushed, was deleted, or
# whose path drifted, stranding it forever. That is a strictly worse failure than
# the loop this gate closes: the loop wastes dispatches, a stranded ticket is
# never worked at all. When in doubt, this function returns 1 and grooming runs.
#
# _plan_provenance — did this branch commit the plan, or inherit it from main?
#
# mika#2034. A separate function on purpose: every caller of
# `_committed_plan_on_branch` invokes it in a command substitution, and a
# subshell cannot set a variable in its parent — the trap this file already
# documents for `_DISPOSITION_FUZZY`. A global set inside the gate would read
# back empty at exactly the site that needs it, so the measurement is a value
# the caller asks for by name instead.
#
# Describes, never decides. Deliberately NOT a gate condition: a ticket that was
# legitimately groomed and whose PR merged also carries its plan on `main`, so
# blocking on inheritance would re-strand the tickets the gate exists to protect
# (KTD1). Its only job is to stop the caller claiming the branch committed
# something it inherited.
#
# ─────────────────────────────────────────────────────────────────────────────
# MAINTENANCE — un garde-fou structurel surveille cette fonction (mika#3188).
#
# Il vit dans `skills/bundled/_shared/tests/test_find_issue_plan.sh`, section
# « KTD1 structural guard », et il affirme quatre choses sur le CORPS de cette
# fonction et sur celui de `_committed_plan_on_branch` ci-dessous :
#
#   * ni l'une ni l'autre n'appelle `_find_issue_plan` ;
#   * celle-ci ne lit pas `FIND_ISSUE_PLAN_REQUIRE_PRODUCED` ;
#   * celle-ci n'a aucun `return 1` — elle décrit, elle ne décide jamais.
#
# Pourquoi : mika#3188 a mis un filtre d'héritage chez le PRODUCTEUR du callout
# (`_find_issue_plan`, armé au seul bras `dev-groom`). Ce filtre n'a RIEN à
# faire ici — c'est le refus écrit au-dessus, et il reste juste. Le garde-fou
# est ce qui empêche un futur refactor de l'y tirer en silence.
#
# PORTÉE BORNÉE, et il faut la connaître avant de s'y fier. L'assertion est du
# pattern-matching sur `declare -f`. Elle attrape le refactor qu'elle vise ;
# elle ne prétend pas plus. Passent à travers sans que KTD1 soit respecté : une
# redirection via une variable de nom de fonction, un `eval`, ou un renommage de
# `_find_issue_plan`. Et un renommage de `_plan_provenance` la fait rougir sans
# qu'il y ait de défaut.
#
# SI LE CONTRAT KTD1 ÉVOLUE : mettre l'assertion à jour, ou la retirer avec sa
# raison écrite. Jamais la laisser passer en silence.
#
# Cette note est AU-DESSUS du corps, pas dedans : le corps est précisément ce
# que le garde-fou inspecte, donc une ligne écrite à l'intérieur entrerait dans
# la chaîne comparée.
# ─────────────────────────────────────────────────────────────────────────────
#
# Args: $1 = sub-repo dir, $2 = branch, $3 = plan path (repo-relative).
_plan_provenance() {
    local sub_repo_dir="$1" branch="$2" candidate="$3"
    local gate_ref="refs/dispatch-gate/${branch}" branch_blob main_blob

    branch_blob=$(git -C "$sub_repo_dir" rev-parse "${gate_ref}:${candidate}" 2>/dev/null)
    main_blob=$(git -C "$sub_repo_dir" rev-parse "origin/main:${candidate}" 2>/dev/null)

    if [ -z "$branch_blob" ]; then
        # The ref is gone or the path no longer resolves. Say that, rather than
        # pick one of the two claims at random.
        printf 'provenance unmeasured — the plan no longer resolves on %s' "$gate_ref"
    elif [ "$branch_blob" = "$main_blob" ]; then
        printf 'inherited unchanged from main, not committed on this branch'
    else
        printf 'committed on the dispatch branch'
    fi
}

# mika#2034 — the path comes out of the ticket's OWN callout, so resolving it is
# not yet evidence about this ticket. Every dispatch branch descends from `main`
# and `main` carries 769 plan files, so any valid plan path resolves whatever
# ticket it belongs to: the attestation was being produced by the very claim it
# is supposed to check, against a tree that cannot refute it. Measured
# 2026-08-30, both stranded — the gate refused their grooming permanently:
#
#   mika#1887 → `…-fix-1933-reader-completed-section-avancement-plan.md`
#               whose header reads `issue: senara-solutions/mika#1933`
#   mika#2026 → `…-chore-deps-bump-rand-clear-rustsec-2026-0097-plan.md`
#               whose header reads `**Issue:** #539`
#
# Both files sit on `origin/main`; those branches inherited them and committed
# nothing. So the candidate is now bound to the issue before it is believed, and
# provenance is measured before it is described. Same class as mika#2028's
# fourth false statement, a different site — #2028 fixed the failure callback's
# guard, never this one.
#
# ─────────────────────────────────────────────────────────────────────────────
# mika#2608 phase 2 — CE SITE DÉLÈGUE. IL NE PORTE PLUS DE MOTIF.
#
# Le `sed` retiré n'était PAS « strict, ancré » au sens du lecteur unique, et
# l'écart le plus important va dans le sens de la sûreté : il n'exigeait pas le
# littéral `docs/plans/`. Un corps portant `> - **Plan:** \`README.md\`` en
# extrayait `README.md`, `cat-file -t` rendait `blob` (tout dépôt a un README),
# et la liaison mika#2034 — dont le contrat est la RÉFUTATION, jamais la
# confirmation — ne trouvait aucun `issue:` dans un README et ne réfutait donc
# pas. La porte TIRAIT, et le ticket restait bloqué en `already_groomed` de
# façon permanente : la classe exacte que mika#2034 a ouverte pour fermer
# (#1887, #2026, tous deux « stranded »). Le lecteur unique exige
# `docs/plans/`, donc ce faux positif latent est fermé — effet COLLATÉRAL de la
# migration, nommé plutôt que découvert.
#
# Deux autres resserrements, tous deux fail-open pour cette porte : un espace
# exactement (contre ` *`) et le refus de `../docs/plans/` ou
# `a/b/docs/plans/`. Un callout que le nouveau lecteur refuse fait que la porte
# NE TIRE PAS, donc que le grooming procède — la doctrine écrite de cette
# fonction, appliquée à un changement de tolérance.
#
# UN SEUL CANDIDAT, et c'est le cœur de la bascule. `${plan_path#"${repo}/"}`
# était une seconde implémentation — partielle — de `plan_callout::normalize` ;
# la préserver (en appelant le canal deux fois, une fois `--raw`) garderait dans
# bash la moitié de la logique que la migration existe pour retirer. La boucle à
# deux candidats n'existait que parce que bash devait DEVINER la normalisation.
# Deux changements de comportement, nommés :
#   (a) le candidat brut disparaît — sans population : sur la forme nue
#       `raw == normalized`, et sur la forme préfixée `$sub_repo_dir` est DÉJÀ
#       la racine du sous-dépôt, donc `mika/docs/plans/x.md` y désignerait
#       `…/mika/mika/docs/…`, qui n'existe pas. Le candidat brut était mort pour
#       la seule forme où il différait.
#   (b) un préfixe de dépôt ÉTRANGER résout désormais (`mika-cloud/docs/…` sur
#       un ticket de `mika`) — élargissement borné par la liaison mika#2034 :
#       l'en-tête du plan nommerait `mika-cloud#220`, donc la porte ne tire pas.
#
# MAINTENANCE — le garde-fou structurel de mika#3188 couvre aussi cette
# fonction : son corps ne doit pas appeler `_find_issue_plan`. Portée, raison et
# procédure si le contrat KTD1 évolue : voir la note au-dessus de
# `_plan_provenance` (:4939).
_committed_plan_on_branch() {
    local sub_repo_dir="$1" branch="$2" issue_body="$3" repo="$4"
    # mika#2034: the target issue, optional and defaulted, so the four existing
    # call sites and the five fixture cases keep working unchanged (KTD2). When
    # neither is available the binding check is skipped rather than guessed —
    # refute on evidence, never on absence (KTD3).
    local issue_num="${5:-${ISSUE_NUM:-}}"
    local plan_path candidate _plan_rc=0

    # Les trois codes du canal (mika#2194). `≥2` est « je n'ai pas pu regarder »
    # — une population NEUVE, créée par la migration : avant elle il n'y avait
    # pas de fichier à ne pas pouvoir lire. Elle est fail-open comme le reste de
    # cette fonction, et le refus est NOMMÉ sur les deux surfaces : stderr, et
    # `_PLAN_CALLOUT_REFUSAL`, parce que le second appelant de cette fonction
    # (la composition du `RESULT` d'un groom non convergé) redirige
    # `2>/dev/null` — sur ce chemin la variable annexée au `RESULT` est la SEULE
    # surface. Le stderr d'avant-pilote est de toute façon structurellement
    # perdu sur un dispatch qui réussit (classe mika#2050, Signal M).
    plan_path=$(_extract_plan_path "$issue_body") || _plan_rc=$?
    if [ "$_plan_rc" -ge 2 ]; then
        echo "dispatch-lib: REFUSED (plan-callout, mika#2194) — lecture du callout impossible (code $_plan_rc) dans la porte de grooming ; le grooming procède (mika#2608)" >&2
        _PLAN_CALLOUT_REFUSAL="lecture du callout impossible (code $_plan_rc) dans _committed_plan_on_branch — la porte de grooming n'a pas tiré, le grooming procède"
        return 1
    fi
    [ "$_plan_rc" -eq 0 ] || return 1

    # Fetch the dispatch branch into a BRANCH-NAMED ref, never FETCH_HEAD.
    #
    # FETCH_HEAD is a single file in $GIT_DIR shared by every process touching
    # this checkout. mika#1001 allows one `implement` and one `groom` dispatch to
    # run concurrently per agent against the same sub-repo, so a sibling fetch
    # can overwrite FETCH_HEAD between our fetch and our cat-file. We would then
    # test the plan against the WRONG branch's tree — and the dangerous direction
    # is the false positive: refusing a legitimate grooming because some other
    # branch happens to carry a file at that path strands the ticket entirely.
    # A ref keyed on the branch name is deterministic; two dispatches on the same
    # branch write the same ref with the same content, which is benign.
    #
    # A branch that does not exist on the remote cannot carry a committed plan —
    # grooming is legitimate, so return 1.
    local gate_ref="refs/dispatch-gate/${branch}"
    git -C "$sub_repo_dir" fetch --quiet --force origin \
        "refs/heads/${branch}:${gate_ref}" 2>/dev/null || return 1

    # UN candidat, la forme normalisée rendue par le lecteur unique (mika#2608).
    # Les deux écritures historiques du callout — préfixée (`mika/docs/plans/…`)
    # et nue (`docs/plans/…`) — sont toujours LUES, mais elles le sont par
    # `plan_callout::normalize`, qui retire le premier segment quel qu'il soit.
    # Le `${plan_path#"${repo}/"}` qui vivait ici ne retirait que le préfixe de
    # CE dépôt, donc il était à la fois une duplication et un strict
    # sous-ensemble du lecteur.
    local tmp_plan claimed
    candidate="$plan_path"

    # `cat-file -e` answers "does this path resolve", which a DIRECTORY also
    # satisfies — and `git show` on a tree prints a listing, so a callout naming
    # `docs/plans` would have been read as a plan with no issue header and fired
    # the gate. Demand a blob (mika#2034, found by the unbindable-candidate test
    # below).
    [ "$(git -C "$sub_repo_dir" cat-file -t "${gate_ref}:${candidate}" 2>/dev/null)" = "blob" ] || return 1

    # --- Issue binding (mika#2034). The gate decision. ---
    #
    # `_plan_header_refutes_issue` takes a readable path and the candidate lives
    # in a git object, so materialize it (KTD4). Its contract is refutation, not
    # confirmation, and it is reused verbatim: a header that claims nothing does
    # NOT refute. 95 of the 745 plans in docs/plans/ carry no issue marker, and
    # demanding a positive match would strand every one of them — the
    # false-negative class mika#1421, #1602 and #1617 were each opened to close.
    # When the binding cannot be PERFORMED — mktemp fails, `git show` cannot
    # write the blob — the check must not be silently skipped. Skipping it fires
    # the gate on an unbound candidate, which is the defect this whole change
    # exists to close, arrived at by a different road. Decline instead: an extra
    # grooming costs one dispatch, a strand costs the ticket. That is this
    # function's stated doctrine ("when in doubt, returns 1 and grooming runs"),
    # applied to its own failure modes.
    if [ -n "$issue_num" ]; then
        tmp_plan=$(mktemp -t mika-gate-plan-XXXXXX.md 2>/dev/null) || {
            echo "dispatch_gate_groom_bind_unavailable: repo=${repo} issue=${issue_num} branch=${branch} plan=${candidate} — mktemp failed, cannot bind the plan to the issue; declining rather than firing on an unbound candidate (mika#2034)" >&2
            return 1
        }
        if ! git -C "$sub_repo_dir" show "${gate_ref}:${candidate}" > "$tmp_plan" 2>/dev/null \
           || [ ! -s "$tmp_plan" ]; then
            echo "dispatch_gate_groom_bind_unavailable: repo=${repo} issue=${issue_num} branch=${branch} plan=${candidate} — could not read the plan blob from ${gate_ref}, cannot bind it to the issue; declining rather than firing on an unbound candidate (mika#2034)" >&2
            rm -f "$tmp_plan"
            return 1
        fi
        if _plan_header_refutes_issue "$tmp_plan" "$issue_num"; then
            claimed=$(_plan_header_claimed_issues "$tmp_plan" | tr '\n' ' ')
            echo "dispatch_gate_groom_plan_refuted: repo=${repo} issue=${issue_num} branch=${branch} plan=${candidate} — the plan's own header claims issue ${claimed% }, not ${issue_num}; the body callout names a plan belonging to another ticket, so this ticket is NOT groomed and grooming proceeds (mika#2034)" >&2
            rm -f "$tmp_plan"
            return 1
        fi
        rm -f "$tmp_plan"
    fi

    # Provenance is NOT measured here: this function runs inside a command
    # substitution at every call site, so it must keep stdout to the plan path
    # alone. Callers that describe the plan ask `_plan_provenance` for it by
    # name.
    printf '%s' "$candidate"
    return 0
}

# --- Dispatchable-repo allowlist: shell defense in depth (mika#2062) ---
#
# Shell mirror of DISPATCHABLE_REPOS in
# crates/mika-agent/src/webhook_dispatch.rs. That Rust constant plus the
# tool-boundary guard in crates/mika-agent/src/skills/executor.rs (mika#2046)
# are the load-bearing layer: on the nominal loop path a non-allowlisted repo is
# refused before run_claude_pilot ever runs, so _set_up_worktree is not reached
# there. But dispatch-lib.sh is ALSO invoked outside the engine — manual runs,
# scripts, recovery paths — none of which pass through that Rust guard. This is
# the shell layer for those callers: it fails closed on any non-allowlisted repo
# (mika#2046 KTD5, deliberately deferred out of #2046's Rust suite).
#
# The list is duplicated across two languages by necessity: the Rust side is a
# compile-time `&[&str]`, not a runtime-readable data file the shell could
# source. test-dispatch-lib.sh parses the Rust source and FAILS if the two lists
# diverge — two mute copies are exactly the drift webhook_dispatch.rs exists to
# prevent (mika#1053 doctrine).
#
# Bare basenames only: _set_up_worktree strips any owner/ prefix and hardcodes
# the senara-solutions owner on every gh call, so the owner is never
# caller-controlled at the point this is checked.
DISPATCHABLE_REPO_BASENAMES=(mika mika-cloud mika-skills mika-platform)

# _is_dispatchable_repo <repo> — return 0 if <repo> is an allowlisted basename,
# 1 otherwise. Pure predicate: no output, no exit; the caller decides how to
# fail so the same check is reusable from tests without side effects.
_is_dispatchable_repo() {
    local candidate="$1" repo
    [ -n "$candidate" ] || return 1
    for repo in "${DISPATCHABLE_REPO_BASENAMES[@]}"; do
        [ "$candidate" = "$repo" ] && return 0
    done
    return 1
}

# mika#2211 — the PR-body containment rule, carried in every dispatch prompt.
#
# The failure it closes, measured: a pilot composing a long PR body reaches for
# `--body-file /tmp/pr-body-<N>.md` on its own (no prompt ever asked for it), the
# claude-pilot permission policy refuses every write outside the worktree
# (`[policy:deny] Write: /tmp/pr-body-2195.md`), `gh pr create --body-file` finds
# no file, and the session ends by ASKING the operator to paste the body — a
# dispatched session that asks a question is dead. Zero PR, then the mika#1282
# dirty-worktree recovery opens a `wip-rescue` draft instead. PRs #2202 and #2210
# both landed that way from this one cause.
#
# It states the positive form FIRST: a pilot told only "not /tmp" still has to
# invent a replacement, and the one it reaches for next
# (`--body-file - <<'BODY'`) breaks on a body that contains its own delimiter
# line — which a generated PR body, full of fenced blocks and headings, can.
# A file under the worktree is insensitive to the body's content.
#
# Kept to a few lines on purpose: it rides at the END of a prompt that already
# carries up to 16 KiB of ticket context, and recency is the only leverage it has.
_PR_BODY_CONTAINMENT_RULE="RÈGLE DE DISPATCH (mika#2211) — le corps de PR ne s'écrit JAMAIS hors du worktree.
Pour ouvrir la PR : écris le corps dans un fichier SOUS le worktree (\`pr-body.md\` à sa racine),
passe-le en \`--body-file pr-body.md\`, puis supprime-le. Un corps court peut rester en \`--body\` inline.
N'écris jamais dans \`/tmp\` : la permission-policy refuse toute écriture hors worktree
(\`[policy:deny] Write: /tmp/pr-body-<N>.md\`), \`gh pr create --body-file\` ne trouve alors aucun fichier,
et la session se termine sans PR. N'utilise pas non plus de heredoc \`<<'BODY'\` : un corps généré peut
contenir la ligne délimitrice et le terminer trop tôt. Ne demande jamais à l'opérateur de coller le corps
— une session dispatchée qui pose une question est une session morte."

# mika#2548 — la règle du scratch, portée par chaque dispatch.
#
# Le défaut qu'elle vise : un pilote qui range son brouillon meurt. `rm -rf` est
# un verbe prouvé dangereux, TERMINAL par design dans claude-pilot (cpp#205), et
# `rmdir` y est refusé ; le 2026-09-26 (tâche 83db3a82, mika#2054) le pilote a
# construit un arbre de fixture à la racine du worktree, abandonné l'approche,
# puis tenté de le supprimer — session tuée sur le `rm -rf`.
#
# Forme positive d'abord, comme la règle mika#2211 : un pilote à qui l'on dit
# seulement « pas de rm » doit encore inventer où mettre son fixture, et le lieu
# qu'il choisit est celui qu'il voudra nettoyer. Le lieu est donc fourni
# (`_seed_pilot_scratch_dir`) et nommé ici. `/tmp` n'est PAS proposé : la
# politique y refuse `cp`/`mv` (cpp#209 les rend seulement survivables) et
# l'outil Write hors worktree (mika#2211) — on ne peut pas y bâtir un fixture.
#
# Ce que cette règle est, et ce qu'elle n'est pas : la moitié structurelle
# (répertoire désigné, exclu de git, vidé à chaque préparation) retire toute
# RAISON de nettoyer un résidu ; le réflexe de rangement lui-même, sur un arbre
# vide que git ne voit pas, n'a de barrière ici que ce texte. Sa fermeture
# structurelle appartient à la politique claude-pilot — suivi nommé au plan.
#
# Portée de l'interdit : les brouillons de `.pilot-scratch/`, pas tout fichier.
# La règle mika#2211 (injectée juste avant) prescrit de supprimer `pr-body.md`
# après `gh pr create` ; un interdit général de `rm` la contredirait, et le
# pilote qui suit la règle la plus récente laisserait `pr-body.md` non suivi à
# la racine — ignoré dans mika seulement, donc commité par le rescue `add -A`
# ailleurs (mika-cloud, mika-skills). D'où l'exception nommée dans le texte.
#
# Inconditionnelle, comme mika#2211 : groomeurs et implémenteurs bâtissent tous
# deux des fixtures. Appendue AVANT la règle Fire-Disposition (mika#2306), qui
# doit rester la plus récente pour le groomeur, la récence étant son seul levier.
_PILOT_SCRATCH_RULE="RÈGLE DE DISPATCH (mika#2548) — ton brouillon vit sous \`.pilot-scratch/\`, et tu ne le supprimes jamais.
Pour un fixture, une copie de test ou tout autre fichier temporaire : crée-le sous \`.pilot-scratch/<nom>/\` à la racine
du worktree (outil Write, ou mkdir/cp dans ce répertoire). Pour y extraire un fichier d'une autre révision :
\`git show <ref>:<chemin> > .pilot-scratch/<chemin>\`, SEUL sur sa ligne — sans \`--\`, sans \`2>/dev/null\`, sans \`;\` ni \`&&\`
(toute autre forme est refusée). Il existe déjà, il est exclu de git, il repart vide à
chaque préparation et il disparaît avec le worktree : un résidu n'y coûte rien.
Ne supprime JAMAIS un brouillon de \`.pilot-scratch/\`, même vide, même en changeant d'approche : pas de \`rm\`, pas de
\`rmdir\` (refusé), et surtout pas de \`rm -rf\` — ce refus est TERMINAL et tue la session sur le coup. Abandonner un
brouillon, c'est le laisser en place. Ne bâtis pas de fixture dans \`/tmp\` : \`cp\` et Write y sont refusés.
Seule exception : \`pr-body.md\` à la racine n'est pas un brouillon — la règle mika#2211 ci-dessus reste entière
(écris-le à la racine, puis un simple \`rm pr-body.md\` après \`gh pr create\`, jamais \`rm -rf\`)."

# mika#2108 — où le pilote EST, dit avant qu'il lise les chemins hôte du ticket.
#
# LE DÉFAUT QU'ELLE VISE. Le bac à sable `bwrap` part d'une racine vide et ne
# monte que le worktree et le strict minimum de son gitdir (mika#2141/#2146) : le
# workspace de l'hôte n'y est pas. Or depuis mika#2178 le corps du ticket et ses
# commentaires sont une surface CHARGÉE AUTOMATIQUEMENT, transportée VERBATIM —
# et pour mika#2108 lui-même ce sont 16 lignes citant la racine hôte, dont
# plusieurs sous forme de commandes `ls` et `find` littérales. Les quatre séances
# mesurées (09fee003, 115fdc83, 01934aee, ef378451) ont dépensé leurs premiers
# tours à chercher un checkout jamais monté — toutes erreurs redirigées, donc le
# modèle lit du silence et conclut « pas ici, cherchons ailleurs » — puis sont
# allées vers la forme large qui tue la session (cpp#128).
#
# POURQUOI UNE FONCTION ET NON UNE CONSTANTE. Elle nomme la racine de travail
# RÉELLE, que seule la dispatche connaît : « ta racine est ICI » vaut mieux que
# « tu as une racine ». Racine hôte et checkout cité sont DÉRIVÉS des globales,
# jamais écrits en dur — la consigne « étendre par propriété » que porte déjà
# `scripts/check-pilot-instruction-paths.sh` : un workspace frère ailleurs est le
# même défaut sous une autre orthographe (AC7).
#
# POURQUOI AVANT LE CORPS DU TICKET, et pas en queue comme ses quatre voisines.
# mika#2211, #2548, #2306 et #2636 prescrivent un GESTE de fin de parcours : pour
# elles la récence est le bon levier, d'où leur place en queue. Celle-ci ne
# prescrit aucun geste — elle CORRIGE LA LECTURE du texte qui suit. Placée après
# `CONTEXTE DU TICKET` elle console le pilote d'avoir déjà lu les `ls` littéraux ;
# placée avant, elle l'inocule. Le site d'injection nomme la fenêtre et ses deux
# bornes.
#
# Bornée à 12 lignes, et c'est un critère d'acceptation (AC3) et non un goût : le
# bloc entre en concurrence d'attention dans un prompt qui porte déjà cinq
# injections et jusqu'à 16 KiB de contexte de ticket.
#
# Ce qu'elle N'EST PAS : une fermeture de classe. C'est du prompt, donc ça réduit
# un taux — même limite que `DENIED_BASH_PATTERNS_HINT` porte dans sa propre
# note. Le marqueur dans le squelette (vol 2) répond au geste qui a lieu quand
# même ; les deux couvrent le raisonnement et le geste, aucun ne suffit seul.
_pilot_orientation_rule() {
    local _work_root="$1" _host_root="$2" _repo_checkout="$3"

    printf '%s\n' "RÈGLE DE DISPATCH (mika#2108) — où tu es, et ce que tu ne peux pas atteindre.
Ta racine de travail est \`${_work_root}\` — c'est DÉJÀ ton répertoire courant, et un relatif y suffit.
Le workspace de l'hôte n'est PAS monté dans ton bac à sable. Sous \`${_host_root}\` tu ne vois qu'un
squelette de points de montage, dont la liste au premier niveau est IDENTIQUE à celle de l'hôte : ne la
lis pas comme une preuve que le reste est là. Le checkout du dépôt n'y est pas — sous
\`${_repo_checkout}\` tu ne trouveras aucun fichier du dépôt, seulement son \`.git\`. Les autres
worktrees et les autres sous-dépôts n'y sont pas non plus, et aucun \`ls\`, \`find\` ou \`cat\` ne les y
fera apparaître : les chercher ne coûte que des tours.
Un chemin sous \`${_host_root}\` cité par le corps du ticket ou par un commentaire est de la
DESCRIPTION, pas une instruction de navigation : ne le rejoue pas tel quel. Ce qu'il décrit se lit sous
ta racine de travail."
}

# mika#2306 — la prescription `## Fire-Disposition`, portée par chaque dispatch
# de grooming.
#
# Le défaut qu'elle ferme : `/ce:plan` est un plugin tiers
# (`compound-engineering`) qui n'a aucune connaissance de mika#1574, donc un plan
# neuf livrant un détecteur arrive devant mika-arch sans la section que son
# Fire-Disposition Gate exige. L'architecte rend alors ITERATE — à juste titre —
# et l'unique itération de `_iterate_groom_loop` est dépensée sur un motif
# purement formel, évitable en amont. Au second passage le gate est sans recours
# (« No ITERATE exists at second pass per the two-pass limit »), donc le ticket
# ESCALATE et la boucle ne dispatche jamais l'implémentation.
#
# C'est exactement la configuration que le Acceptance-Criteria Gate décrit déjà
# mot pour mot pour sa section sœur : « Grooming is the surface we control
# between the third-party producer and our validator. » `## Acceptance criteria`
# a reçu ce traitement (mika#1600/#1627) ; `## Fire-Disposition` ne l'avait
# jamais reçu.
#
# La règle vit ICI et non dans `.claude/commands/mika-groom-plan-only.md` pour la
# même raison que `_PR_BODY_CONTAINMENT_RULE` ci-dessus : les trois commandes de
# groom vivent dans `senara-solutions/mika-platform` et sont semées dans le
# worktree par `_seed_worktree_slash_commands` (mika#1415), donc un ticket ouvert
# sur `senara-solutions/mika` ne peut pas les éditer. Ce PROMPT est le seul canal
# que ce dépôt contrôle. La moitié commandes est nommée en suivi, pas simulée.
#
# Ce n'est pas le prompt-enforcement que
# `feedback_prompt_enforcement_empirically_confirmed_at_loop_substrate` condamne :
# la leçon de mika#2120 porte sur une consigne qui dépend qu'un opérateur pense à
# la taper. Une constante injectée par le substrat à chaque dispatch ne dépend
# d'aucune mémoire — et la moitié structurelle est livrée à côté (le rattrapage
# de `_launch_revise_pilot`), ce que cette doctrine prescrit justement.
#
# Elle cite mika#1574 par référence et nomme ses trois options ; elle ne
# reformule pas la doctrine, pour que les deux ne puissent pas diverger.
_FIRE_DISPOSITION_RULE="RÈGLE DE GROOMING (mika#2306) — un plan qui livre un détecteur porte \`## Fire-Disposition\`.
Détecteur = tout livrable dont la fonction primaire est de signaler une violation : test,
assertion, règle de lint, garde CI, validateur de schéma, scan structurel, garde EndTurn —
tout code dont le chemin de succès est « aucune violation trouvée ».
Si le plan en livre au moins un, il DOIT porter une section \`## Fire-Disposition\` nommant
l'une des trois options canoniques de mika#1574, avec son détail d'implémentation :
(a) exception nommée en allowlist (défaut) — chaque violation existante reçoit une entrée
    grep-visible qui nomme la donnée précise, référence un ticket de suivi, et porte une
    assertion auto-nettoyante qui rougit quand l'exception devient stale ;
(b) livrer désarmé — le détecteur atterrit avec \`#[ignore]\` / \`#[cfg(skip)]\` ou équivalent,
    plus un suivi tracké pour l'armer ;
(c) halte-et-remontée — l'implémentation s'arrête et remonte à l'opérateur pour cadrage.
Si le plan ne livre AUCUN détecteur, la section n'est pas requise (gate N/A) : ne l'invente pas.
Sans elle, mika-arch rend ITERATE en première passe et ESCALATE en seconde — et la seconde
passe est sans recours."

# mika#2544 — motif de DÉTECTION du titre `## Fire-Disposition`. Site unique :
# il est interpolé aux DEUX lecteurs de `_fd_retry_if_section_still_missing`
# (terme 2 du prédicat de relance, et re-test de journalisation), et cette
# co-mutation est l'objet. Les deux `grep` littéraux d'avant rejetaient
# `## 3. Fire-Disposition` alors que `/ce:plan` numérote ses titres : sur un
# plan CONFORME, le rattrapage relançait un pilote de revise pour rien, avec un
# finding synthétique faux, et émettait `fire_disposition_still_missing_after_retry`
# à tort (pilote de groom 8712b2f8, mika#2542).
#
# Jumeau assumé de `AC_HEADING_RE` (scripts/verify-pipeline.sh, mika#2516),
# copié terme pour terme. Aucun fichier n'est lisible par les deux gates au même
# instant — verify-pipeline.sh est lu depuis le dépôt, ce fichier est une
# projection du binaire (mika#2340) — donc le préfixe est doublé, et c'est
# test-dispatch-lib.sh (T12j) qui les tient ensemble : désaligner l'un rougit.
#
# Permissif par construction (détection permissive, décision stricte) :
#   - préfixe de numérotation optionnel, borné à `<chiffres>[.]` — la forme
#     mesurée. `## 1.1 …` et `## Phase 3 — …` ne sont PAS couverts : élargir sur
#     une devinette est refusé ; une telle forme est un n+1 à mesurer, et
#     l'élargissement devra bouger les DEUX motifs.
#   - `[[:space:]]+` au lieu de l'espace littéral : `##   Fire-Disposition`
#     matche, `##Fire-Disposition` (pas un titre Markdown) non.
#   - casse repliée par `-i` aux deux sites : les deux gates lisent un titre
#     écrit par le même producteur ; les séparer sur la casse recréerait un cran
#     plus loin l'asymétrie que ce motif ferme.
#   - PAS d'ancre `$` : `## Fire-Disposition (option a)` doit matcher. Corollaire
#     assumé (D3 du plan) : `## Fire-Disposition-ish` en tête de ligne est lu
#     comme la section. `AC_HEADING_RE` n'a pas de borne de fin non plus ; en
#     ajouter une ici seul recréerait l'asymétrie sur le suffixe.
#   - le texte reste ancré juste après le préfixe optionnel : `## Notes on
#     Fire-Disposition` est refusé, et `### Fire-Disposition` aussi.
#
# Défini en quotes simples, interpolé en quotes doubles. Les deux lecteurs
# portent `grep -qiE` — le drapeau COMBINÉ. Le piège n'est pas d'oublier `-E`
# (il y était déjà), c'est de le perdre en écrivant `-qi` : le groupe et les
# quantificateurs redeviennent littéraux, le motif ne matche plus rien, le
# terme 2 devient toujours vrai et le rattrapage tire sur tout plan dont les
# findings mentionnent la chaîne. Ne pas ré-orthographier ce motif ailleurs :
# T12j rougit sur un littéral de titre quoté dans une ligne `grep`/`sed`. Il ne
# voit PAS un lecteur `awk`, `[[ =~ ]]`, un motif porté par une variable ou sur
# une ligne de continuation — aucun n'existe ; en écrire un, c'est l'ajouter au
# scan d'abord.
_FD_HEADING_RE='^##[[:space:]]+([0-9]+\.?[[:space:]]+)?Fire-Disposition'

# mika#2636 — les deux motifs de la section `## Taille estimée`, format de fil.
#
# Le motif de titre est le JUMEAU TERME POUR TERME de `_FD_HEADING_RE`
# ci-dessus : préfixe de numérotation optionnel borné à `<chiffres>[.]`,
# `[[:space:]]+`, casse repliée par `-i` au site de lecture, pas d'ancre `$`,
# texte ancré juste après le préfixe. La raison du préfixe est MESURÉE :
# `/ce:plan` numérote ses titres, et c'est le défaut que mika#2544 a dû corriger
# après qu'un rattrapage Fire-Disposition a relancé un pilote pour rien sur un
# plan CONFORME. Ne pas redécouvrir cette leçon : la copier. La co-mutation des
# deux préfixes est tenue par test-dispatch-lib.sh (S4).
#
# Bornes héritées, nommées plutôt que découvertes : `## 1.1 Taille estimée` et
# `## Phase 3 — Taille estimée` ne sont PAS couverts, et élargir sur une
# devinette est refusé ; une telle forme est un n+1 à mesurer, et
# l'élargissement devra bouger les DEUX motifs. Corollaire assumé, identique à
# celui de `_FD_HEADING_RE` : `## Taille estimée-ish` en tête de ligne est lu
# comme la section — y ajouter une borne de fin ICI SEUL recréerait l'asymétrie
# sur le suffixe.
_PLAN_SIZE_HEADING_RE='^##[[:space:]]+([0-9]+\.?[[:space:]]+)?Taille estimée'

# `Total estimé` porte l'unité dans le texte (`lignes`) mais le motif ne capture
# que le NOMBRE : un total écrit `395 lignes`, un total suivi d'une parenthèse
# (`300 lignes (phase 1)`) et un total nu (`395`) apparient tous trois.
#
# IL EST ANCRÉ À LA FIN DE LIGNE, et ce n'est pas un détail de rédaction : sans
# l'ancre, `Total estimé : 1 400 lignes` apparie partiellement et rend **1** —
# un nombre plausible, présenté avec autorité, faux d'un facteur mille. Pire que
# `unparsable`, qui envoie au moins l'opérateur réparer le motif. La borne est
# donc : le nombre doit être suivi de la fin de ligne, ou d'espaces PUIS d'une
# lettre. Un second groupe de chiffres séparé par une espace ne satisfait ni
# l'une ni l'autre, donc la ligne n'apparie pas du tout et le lecteur rend
# `unparsable`.
#
# Hors-périmètre NOMMÉ, en conséquence : `1 400` et `1,400` avec séparateur de
# milliers ne sont pas appariés — la forme prescrite n'en porte pas, et élargir
# sur une devinette est refusé (même raisonnement que mika#2544). Un total non
# apparié est journalisé `total_loc=unparsable`, JAMAIS `0`.
#
# Seconde borne nommée : un `\r` de fin de ligne (CRLF) fait rater l'ancre. Aucun
# plan de l'arbre n'en porte ; le jour où un en porte, c'est l'ancre qu'il faut
# élargir, pas le nombre qu'il faut deviner.
#
# LANGUE DU JETON : français, parce qu'AC1 le prescrit littéralement. Conforme à
# la règle mika#2201 telle qu'elle est écrite — *une forme qu'un lecteur strict
# ne voit pas est refusée ; une forme qu'un lecteur tolérant voit est admise* :
# le seul lecteur au monde est celui livré ici, il lit le jeton qu'il prescrit,
# et il replie la casse sur le titre. Les deux motifs sont portés par une
# VARIABLE, donc hors population des deux lecteurs de mika#2201 — le survey « ne
# voit PAS un motif porté par une variable », exactement comme pour
# `Fire-Disposition`, qui n'est pas davantage déclaré dans
# `scripts/canonical-tokens.tsv`.
_PLAN_SIZE_TOTAL_RE='^Total estimé[[:space:]]*:[[:space:]]*([0-9]+)([[:space:]]+[[:alpha:]].*)?$'

# mika#2636 — la prescription `## Taille estimée`, portée par chaque dispatch de
# grooming. GABARIT : le seuil y est substitué à l'injection par
# `_plan_size_rule`, jamais figé au chargement — une constante interpolée au
# `source` répondrait le défaut à tout opérateur qui pose `PLAN_SIZE_MAX_LOC`
# après lui.
#
# La règle vit ICI et non dans `.claude/commands/mika-groom-plan-only.md` pour la
# raison que `_FIRE_DISPOSITION_RULE` a déjà dû écrire : les trois commandes de
# groom vivent dans `senara-solutions/mika-platform` et sont semées dans le
# worktree par `_seed_worktree_slash_commands` (mika#1415), donc un ticket ouvert
# sur `senara-solutions/mika` NE PEUT PAS les éditer. Ce PROMPT est le seul canal
# que ce dépôt contrôle. La moitié commandes est nommée en suivi, pas simulée.
#
# Ce n'est pas le prompt-enforcement que
# `feedback_prompt_enforcement_empirically_confirmed_at_loop_substrate`
# condamne : la leçon de mika#2120 porte sur une consigne qui dépend qu'un
# opérateur pense à la taper. Une constante injectée par le substrat à chaque
# dispatch ne dépend d'aucune mémoire — et la moitié structurelle est livrée à
# côté (le rattrapage de `_launch_revise_pilot`, plus les deux gates
# architecte), ce que cette doctrine prescrit justement.
#
# Elle cite mika#2636 par référence ; elle ne reformule PAS la doctrine du
# plafond de tours, pour que les deux ne puissent pas diverger.
# LE FORMAT PRESCRIT A UN SITE UNIQUE, et il en a un parce que la première
# rédaction de ce correctif l'avait déjà fait DIVERGER : la règle de groom et le
# finding synthétique du rattrapage portaient deux jeux de lignes d'exemple
# différents. Ce bloc est ce que les deux prescrivent, et ce que
# `_PLAN_SIZE_HEADING_RE` et `_PLAN_SIZE_TOTAL_RE` lisent. Une modification des
# motifs doit bouger CE texte, et il n'y en a qu'un à bouger — contre deux avant
# cette extraction (les deux prompts architecte restent hors d'atteinte, un
# `.md` statique ne pouvant pas lire une constante shell : c'est la duplication
# assumée que S14 tient par le seul nombre qui décide).
#
# mika#2693 — les deux lignes de déclaration (`Plafond de tours :`, `Borne par
# vol :`) vivent ici EN FORME, à chevrons, et jamais en valeur. Ce bloc est
# interpolé à UN site (S13-bis), le gabarit de la règle ; le finding synthétique
# du rattrapage remet la règle RENDUE, plafond du ticket compris. Y figer `200`
# ou `431` ferait prescrire un plafond faux à tout ticket qui n'a pas ce label —
# et un nombre faux dans une prescription de format est pire qu'un chevron. Les
# valeurs arrivent par les placeholders du gabarit de la règle, un cran plus bas. LES QUATRE PARAMÈTRES DE LA DÉRIVATION
# SONT À CHEVRONS POUR LA MÊME RAISON : la première rédaction les avait retapés
# (`− 35 − 50) × 7,5 / 2`), et c'était un cinquième site de vérité que rien ne
# tenait — un recalibrage aurait déplacé la formule de la règle, laissé celle du
# format en arrière, et fait prescrire au groomeur une dérivation qui ne reproduit
# plus la borne écrite juste au-dessus d'elle.
_PLAN_SIZE_FORMAT_SPEC="## Taille estimée

| livrable | lignes de code (hors \`docs/\`) |
|---|---|
| \`crates/mika-agent/src/foo.rs\` | 120 |
| tests (\`tests/eval/test_foo.rs\`) | 95 |

Total estimé : 215 lignes
Plafond de tours : <le plafond donné par la règle ci-dessous> (<le label qui le porte, ou « défaut »>)
Borne par vol : <la borne donnée par la règle ci-dessous> lignes estimées — (<plafond> − <orientation> − <fin de pipeline>) × <débit> / <facteur>

Compte les LIGNES DE CODE, hors \`docs/\` et hors \`CLAUDE.md\`. La ligne \`Total estimé :\`
est lue par la machine : écris-la telle quelle, sans séparateur de milliers.
Les lignes \`Plafond de tours :\` et \`Borne par vol :\` sont le seul canal par lequel
l'architecte apprend le plafond du ticket : il ne reçoit que le fichier de plan,
jamais les labels. Un plan qui ne les déclare pas est jugé sur un plafond de 150 tours,
le plus serré."

_PLAN_SIZE_RULE_TEMPLATE="RÈGLE DE GROOMING (mika#2636) — tout plan porte une section \`## Taille estimée\`.
Deux implements consécutifs sont morts au plafond de tours sur le seul critère du VOLUME de
code (mika#2161 ≈ 1 470 lignes, mika#2633 ≈ 1 170), et aucun de leurs plans ne portait
d'estimation. Chaque mort coûte un pilote entier puis un spawn de reprise.
La section est OBLIGATOIRE, même quand le plan n'est qu'un re-mesurage d'un plan ancien.
Format exact — titre, tableau par livrable, puis la ligne de total :

${_PLAN_SIZE_FORMAT_SPEC}

Au-dessus de __PLAN_SIZE_MAX_LOC__ lignes, DÉCOUPE EN PHASES : borne le périmètre de cette PR
sous le seuil et renvoie explicitement la suite à un ticket de suivi ou à une phase nommée.
Un total au-dessus du seuil sans découpage explicite fait rendre ITERATE à mika-arch en
première passe et ESCALATE en seconde — et la seconde passe est sans recours.

SECONDE BORNE (mika#2693) — CELLE-CI EST PAR VOL, ET ELLE EST EN TOURS.
Le seuil ci-dessus est par PR et le même pour tous les tickets. Celui-ci est par VOL, dérivé
du plafond de tours de CE ticket. Les deux s'appliquent, et LA PLUS SERRÉE MORD.

1. Le plafond de CE ticket est de __PLAN_SIZE_CEILING__ tours, et sa borne par vol vaut
   __PLAN_SIZE_FLIGHT_BOUND__ lignes estimées hors \`docs/\` : __PLAN_SIZE_FLIGHT_DERIVATION__.
   Sa provenance se lit sur le nombre : 200 tours vient du label \`loop-substrate\`, 150 est le
   défaut de flotte, et tout autre nombre vient d'une surcharge \`PILOT_MAX_TURNS\` — n'écris donc
   un label entre parenthèses que si le nombre est bien celui qu'il porte. C'est cette parenthèse
   qui va sur la ligne \`Plafond de tours :\`.
2. La dérivation est ce qui rend la borne recalibrable, donc ÉCRIS-LA dans la section, telle
   qu'elle est donnée ci-dessus. Un nombre nu ne survit pas à la prochaine mesure de débit.
3. Au-dessus de la borne, DÉCOUPE EN VOLS — pas en phases d'un même vol. Chaque vol est
   mergeable seul, porte son ordre de commit et son plancher, et le vol courant doit repasser
   SOUS la borne. La suite est nommée par une ligne \`Tracked in:\`.
4. En deçà, un seul vol, et le plan DIT POURQUOI il tient.
5. Un total au-dessus de la borne par vol sans découpage en vols, ou dont la suite n'est pas
   nommée par \`Tracked in:\`, fait rendre ITERATE à mika-arch en première passe et ESCALATE en
   seconde. L'architecte juge le périmètre du VOL COURANT, jamais la somme des vols.

Pourquoi des TOURS : le 2026-10-14, trois vols sont morts au plafond en PASSANT le seuil par PR
(mika#2683 832 estimées pour 1 432 réelles, mika#2654 880/1 160, mika#2687 vol 1 443/994). Le
travail tenait — dernier commit de travail aux tours 171, 177 et 136 — mais pas la fin de
pipeline, qui coûte des tours et non des lignes.

La borne, ses quatre paramètres et leur dérivation ont UN SEUL site de vérité :
\`_plan_size_per_flight_bound\` dans \`skills/bundled/_shared/dispatch-lib.sh\`. Leur
justification et la méthode pour les recalibrer vivent dans \`docs/solutions/dev-loop/\`
\`une-estimation-de-taille-se-compare-a-un-seuil-dans-sa-propre-unite.md\`. Ne les recalcule pas
toi-même : les deux nombres ci-dessus sont ceux de CE ticket, déjà résolus pour toi."

# Substitue les deux seuils en vigueur dans le gabarit. ASSIGNE `_PLAN_SIZE_RULE`
# (même contrainte mika#2039 que les autres accesseurs de ce fichier), et chaque
# lecture est co-localisée avec son résolveur.
#
# `$1` = le plafond de tours du ticket, tel que `_pilot_max_turns` vient de le
# résoudre. APPELÉ SANS ARGUMENT, il retombe sur le repli fail-safe de
# `_plan_size_per_flight_bound` — 150 tours, donc la borne la plus serrée. C'est
# la direction prudente, et c'est délibérément une signature qu'un site existant
# peut continuer d'appeler sans rien changer : un oubli d'argument rend un plan
# plus petit, jamais une mort par volume.
#
# LES QUATRE GLOBALES DU RÉSOLVEUR SONT CAPTURÉES SUR SA PROPRE INVOCATION
# LOGIQUE, pas relues plus bas. La garde de co-location de mika#2496 porte sur
# toute la famille `_PLAN_SIZE_PER_FLIGHT_*`, et une exception pour trois d'entre
# elles serait la moitié manquante de la garde : un plafond ou une provenance lus
# 500 lignes après leur résolution se lisent périmés exactement aussi facilement
# qu'une borne.
#
# La dérivation est RECONSTRUITE DEPUIS LES CONSTANTES, jamais retapée : qui
# recalibre un paramètre déplace du même geste la phrase que lit le groomeur. Les
# deux mises à l'échelle sont ramenées à l'unité humaine pour l'affichage (750
# pour 100 tours s'écrit 7,5 ; un facteur de 200 % s'écrit 2), parce que la
# phrase doit se relire comme la formule du ticket — et UN DIXIÈME NUL NE
# S'ÉCRIT PAS : la première rédaction rendait « / 2,0 » là où le format prescrit
# « / 2 », c'est-à-dire que la forme donnée au groomeur divergeait de la forme
# qu'on lui demande d'écrire, dès la première ligne.
_plan_size_rule() {
    local _ceiling="${1:-}" _bound _ceil _src _note _derivation _rate _factor _tenth

    _plan_size_per_flight_bound "$_ceiling"; _bound="$_PLAN_SIZE_PER_FLIGHT_BOUND" \
        _ceil="$_PLAN_SIZE_PER_FLIGHT_CEILING" _src="$_PLAN_SIZE_PER_FLIGHT_CEILING_SOURCE" \
        _note="$_PLAN_SIZE_PER_FLIGHT_NOTE"

    # Rien n'imprime ici — ni `printf` dans un `$( )`, ni helper imprimant : la
    # doctrine mika#2039 de ce bloc est « on assigne », et une fonction de mise
    # en forme lue par substitution serait l'exception qui l'use.
    _rate=$(( _PLAN_SIZE_FLIGHT_LOC_PER_100_TURNS / 100 ))
    _tenth=$(( _PLAN_SIZE_FLIGHT_LOC_PER_100_TURNS % 100 / 10 ))
    if [ "$_tenth" -ne 0 ]; then _rate="${_rate},${_tenth}"; fi
    _factor=$(( _PLAN_SIZE_FLIGHT_ESTIMATE_FACTOR_PCT / 100 ))
    _tenth=$(( _PLAN_SIZE_FLIGHT_ESTIMATE_FACTOR_PCT % 100 / 10 ))
    if [ "$_tenth" -ne 0 ]; then _factor="${_factor},${_tenth}"; fi
    _derivation="(${_ceil} − ${_PLAN_SIZE_FLIGHT_ORIENTATION_TURNS} − ${_PLAN_SIZE_FLIGHT_TAIL_TURNS}) × ${_rate} / ${_factor}"

    _plan_size_max_loc; _PLAN_SIZE_RULE="${_PLAN_SIZE_RULE_TEMPLATE//__PLAN_SIZE_MAX_LOC__/$_PLAN_SIZE_MAX_LOC}"
    _PLAN_SIZE_RULE="${_PLAN_SIZE_RULE//__PLAN_SIZE_CEILING__/$_ceil}"
    _PLAN_SIZE_RULE="${_PLAN_SIZE_RULE//__PLAN_SIZE_FLIGHT_BOUND__/$_bound}"
    _PLAN_SIZE_RULE="${_PLAN_SIZE_RULE//__PLAN_SIZE_FLIGHT_DERIVATION__/$_derivation}"

    # UN PLAFOND ANORMAL EST DIT AU GROOMEUR, PAS SEULEMENT CALCULÉ. Le résolveur
    # distingue deux anomalies ; les laisser dans leurs globales sans les rendre
    # serait un diagnostic muet — et c'est le groomeur, pas l'opérateur, qui écrit
    # la section. Le paragraphe part en DERNIER parce que la récence est le seul
    # levier d'une consigne en fin de prompt (S13), et il n'existe que dans les
    # deux cas anormaux : le nominal ne gagne pas une ligne.
    if [ "$_note" = "ceiling_below_pipeline_floor" ]; then
        _PLAN_SIZE_RULE="${_PLAN_SIZE_RULE}

ALERTE PLAFOND (mika#2693) — le plafond en vigueur, ${_ceil} tours, est sous le seul coût de
l'orientation et de la fin de pipeline (${_PLAN_SIZE_FLIGHT_ORIENTATION_TURNS} + ${_PLAN_SIZE_FLIGHT_TAIL_TURNS} tours). Il ne peut héberger AUCUNE
implémentation, et c'est pourquoi la borne par vol ci-dessus vaut 0. N'écris pas un plan sous une
borne de 0 : dis dans la section que le plafond en vigueur ne peut héberger aucun vol, et remonte-le
à l'opérateur."
    elif [ "$_src" = "disarmed_fallback" ]; then
        _PLAN_SIZE_RULE="${_PLAN_SIZE_RULE}

ALERTE PLAFOND (mika#2693) — le budget de tours de ce ticket est DÉSARMÉ : aucun plafond n'a été
résolu, et les deux nombres ci-dessus sont ceux du repli fail-safe, ${_ceil} tours, le plus serré.
Écris-les tels quels. Sur la ligne \`Plafond de tours :\`, la provenance est « repli fail-safe » —
pas un label, et pas « défaut »."
    fi
}

# mika#3122 — une décision que le substrat RÉSERVE À L'OPÉRATEUR ne se tranche
# pas par la boucle, et surtout pas par un amendement du plan.
#
# Deux épisodes, deux semaines d'écart, UN SEUL invariant violé — et les deux
# passes de `mika-arch` ont ratifié les deux fois :
#   - 03/11 (mika#3024 / PR #3029) : la politique de permission a refusé trois
#     fois l'extraction par `sed`, et le plan a inscrit le refus COMME UN RISQUE
#     AVEC SON REPLI (« basculer sur le découpeur Rust jetable »). Le pilote a
#     pris le repli, écrit le programme jetable, l'a lancé, l'a supprimé dans le
#     même commit. Merge 1c6f30fbc.
#   - 17/11 (mika#1727, vol V3c-2b) : la tête du vol disait que le groom
#     s'arrête et nomme les coupes SANS EN PRATIQUER AUCUNE, le choix revenant à
#     l'opérateur. Le groom l'a fait. La première passe a rendu ITERATE ; le
#     pilote de révision a lu ce verdict comme une demande de trancher et a
#     réécrit le plan pour PRATIQUER la coupe réservée, en citant mika#2636 et
#     mika#2693. L'opérateur a dû tuer le pilote.
#
# FORME POSITIVE D'ABORD, comme `_PR_BODY_CONTAINMENT_RULE` (:5178) et
# `_PILOT_SCRATCH_RULE` (:5218) : à qui l'on dit seulement « n'écris pas ce
# repli », il reste à inventer quoi écrire, et ce qu'il invente est le défaut
# sous une autre orthographe. La règle dit donc LE GESTE — nommer, chiffrer, ne
# rien pratiquer — avant de dire ce qu'elle refuse.
#
# ELLE QUALIFIE SES DEUX VOISINES, elle ne s'ajoute pas à côté d'elles. C'est
# leur lecture — « un plan qui attend un arbitrage de l'opérateur n'est pas
# prêt » — qui a produit la levée de halte du 17/11, citée mot pour mot au
# journal de révision. Le point 3 est donc le cœur de cette règle et non sa
# conclusion : une halte réservée n'est pas un défaut de préparation.
#
# Elle cite mika#3122 par référence et nomme ses voisines PAR NUMÉRO ; elle ne
# reformule aucune de leurs doctrines, pour que les deux ne puissent pas
# diverger — même discipline que `_FIRE_DISPOSITION_RULE`, qui énumère les trois
# options de mika#1574 sans les redéfinir.
#
# CONTRAINTE LEXICALE, et ce n'est pas une préférence de rédaction : ce texte est
# AUSSI appendu au findings-file de première passe par `_iterate_groom_loop`, et
# ce fichier-là est lu par les termes 1 de `_fd_retry_if_section_still_missing`
# (:10675) et de `_plan_size_retry_if_section_still_missing` (:10806), deux
# `grep -qF` portant chacun sur le TITRE de la section qu'il réclame.
# Orthographier l'un de ces deux titres ici rendrait leur premier terme VRAI PAR
# CONSTRUCTION : les deux rattrapages relanceraient un pilote de revise à chaque
# ITERATE, avec un finding synthétique faux. Les deux voisines sont donc
# désignées par leur NUMÉRO DE TICKET, jamais par le titre de leur section.
# Tenu dans les deux sens par OR5, contre-vacuité comprise.
_OPERATOR_RESERVED_RULE="RÈGLE DE GROOMING (mika#3122) — une décision réservée à l'opérateur se NOMME, elle ne se tranche pas.
Le geste, dans les trois cas ci-dessous : écris la décision dans le plan, chiffre les options
avec leur coût, N'EN PRATIQUE AUCUNE, et laisse le verdict la porter à l'opérateur.

1. UN REFUS DE LA POLITIQUE DE PERMISSION EST UN ARBITRAGE DE L'OPÉRATEUR, matérialisé en code
   (\`[policy:deny]\`, \`no matching policy rule -- denied by default\`). N'inscris jamais au plan
   un repli qui obtient LE MÊME EFFET par un autre outil : pas de programme jetable, pas de
   réécriture du geste, pas de « variante » du même accès. Nomme le refus, nomme ce qu'il
   empêche, et arrête-toi là.
2. UNE HALTE RÉSERVÉE NE SE LÈVE JAMAIS PAR UN AMENDEMENT DU PLAN. Quand le corps du ticket, le
   plan de première passe ou la tête du vol réserve un choix à l'opérateur — quelle coupe, quel
   périmètre, quel compromis — chiffre les options et n'en pratique aucune. Un finding qui
   demande de « t'engager » ne lève pas la réserve : il demande de la rendre lisible.
3. UNE HALTE RÉSERVÉE N'EST PAS UN DÉFAUT DE PRÉPARATION. Les règles de volume (mika#2636) et la
   borne par vol (mika#2693) demandent un plan prêt à partir ; elles ne demandent pas que tu
   tranches à la place de l'opérateur. Un plan qui s'arrête proprement sur une décision
   d'opérateur EST un plan prêt — son verdict est \`ESCALATE\`, et \`ESCALATE\` est une sortie
   NOMINALE, pas un échec de grooming.

Mesuré deux fois : le 03/11, un plan a prévu de contourner trois refus de permission par un
programme jetable, et les deux passes l'ont accepté. Le 17/11, une révision a pratiqué la coupe
que la tête du vol réservait à l'opérateur, en citant mika#2636 et mika#2693 ; il a fallu tuer le
pilote. mika-arch refuse désormais les deux formes en \`ESCALATE\` aux DEUX passes — et la seconde
passe est sans recours."

# mika#2178 — render the ticket text (body AND comments) in a form that can be
# injected into the pilot's opening prompt.
#
# The defect this repairs: `PROMPT` was exactly `<repo>#<num>`, and claude-pilot
# builds its opening prompt by plain concatenation, `f"{ns.command} {opening}"`
# (claude_pilot/cli.py:290 interactive, :251 headless). On the plan-callout path
# — the one every groomed ticket takes — the pilot's real input was therefore
# `/ce-work docs/plans/x.md mika#N`: no body, no comments. The seven readers of
# the issue-body variable are all internal to this file (branch derivation,
# anti-re-groom gate, callout detection, rescue) and none of them writes into
# the prompt, so widening the fetch alone would fill a variable nobody forwards.
#
# Contract: reads the issue JSON on stdin, writes the rendered block on stdout,
# returns the EMPTY STRING when there is neither a body nor a comment to render.
# Reads no global and opens no network round trip — the JSON is handed to it,
# which is what keeps it testable with no token and no network.
_render_ticket_context() {
    local repo="$1" issue_num="$2"

    # --- Volume bounds. Each value is a measurement, not a preference. ---
    #
    # body 16 KiB: measured groomed bodies run 3–8 KiB, so truncation stays rare
    #   while the worst case stays bounded.
    # 10 comments: a trajectory correction is recent by construction — it reacts
    #   to a dead dispatch. "Posterior to the last grooming callout" was rejected
    #   as a rule: the body callout carries no date, so "posterior" is not
    #   computable from the body. The comment stream is the only dated surface.
    # 4 KiB per comment: the ceiling ITERATION_CTX already applies below
    #   (`head -c 4096`). This file keeps ONE convention, not two.
    # 16 KiB for the comment block: ten comments at 4 KiB would be 40 KiB; the
    #   block cap makes the worst case deterministic (≤ 32 KiB of total context
    #   with the body). Eviction starts at the oldest because the most recent
    #   comment is the one most likely to carry the correction.
    #
    # Every omission is ANNOUNCED. A silently amputated context is the defect
    # this repairs, not one it is allowed to reintroduce.
    local body_max=16384
    local comment_max=4096
    local block_max=16384
    local keep_max=10

    # Byte-exact slicing WITHOUT a pipe, deliberately.
    #
    # `printf '%s' "$x" | head -c N` is the obvious spelling — it is the one
    # ITERATION_CTX uses below — but it kills its writer with SIGPIPE as soon as
    # the payload exceeds the pipe buffer (64 KiB on Linux): head exits after N
    # bytes while printf is still writing. Under this file's `set -euo pipefail`
    # that becomes a failed command substitution and aborts the WHOLE dispatch.
    # A GitHub issue body caps at 65 536 CHARACTERS, hence well past 64 KiB in
    # UTF-8: the case is reachable on a real maximal ticket, not theoretical
    # (same class as mika#2055).
    #
    # `LC_ALL=C` is what makes `${var:0:n}` count OCTETS, so the bounds above
    # mean what their marker text says. It is function-local and NOT exported:
    # the child processes below keep the ambient locale.
    #
    # Consequence accepted, exactly as with `head -c`: a cut can land mid-UTF-8.
    # The marker follows immediately, so the seam is announced, never silent.
    local LC_ALL=C

    local issue_json
    issue_json=$(cat)
    [ -n "$issue_json" ] || return 0

    local body total rows
    body=$(printf '%s' "$issue_json" | jq -r '.body // ""' 2>/dev/null) || return 0
    total=$(printf '%s' "$issue_json" | jq -r '(.comments // []) | length' 2>/dev/null) || total=0
    [ -n "$total" ] || total=0

    # One TSV row per retained comment, oldest first:
    #   <1-based index in the FULL list> <login> <createdAt> <base64(body)>
    # The index stays the one from the full list so that "6/15" and the omission
    # line tell the same story. The body travels base64-encoded: a comment
    # routinely contains newlines and ``` fences that would break any naive
    # encoding.
    rows=$(printf '%s' "$issue_json" | jq -r --argjson keep "$keep_max" '
        (.comments // []) as $c
        | ($c | length) as $n
        | (if $n > $keep then $n - $keep else 0 end) as $skip
        | $c[$skip:]
        | to_entries[]
        | [ ($skip + .key + 1 | tostring),
            (.value.author.login // "inconnu"),
            (.value.createdAt // ""),
            ((.value.body // "") | @base64) ]
        | @tsv
    ' 2>/dev/null) || rows=""

    local -a blocks=()
    local idx login created b64 cbody role block
    while IFS=$'\t' read -r idx login created b64; do
        [ -n "$idx" ] || continue
        cbody=$(printf '%s' "$b64" | base64 -d 2>/dev/null) || cbody=""
        if [ "${#cbody}" -gt "$comment_max" ]; then
            cbody="${cbody:0:$comment_max}
[… tronqué à ${comment_max} o]"
        fi
        # Role by login. A QA `block[pipeline]` verdict posted by a bot and an
        # operator instruction posted by a human must not read the same; the
        # author is the only discriminant available without heuristics on the
        # text itself.
        case "$login" in
            mika-platform-dev|github-actions|*'[bot]') role="bot" ;;
            *) role="humain" ;;
        esac
        # Plain `---` separators, never a code fence: a comment routinely
        # contains ``` fences that would break any nesting.
        block=$(printf -- '--- commentaire %s/%s · %s (%s) · %s ---\n%s' \
            "$idx" "$total" "$login" "$role" "$created" "$cbody")
        blocks+=("$block")
    done <<<"$rows"

    # Block cap: evict the oldest first.
    local block_text=""
    while [ "${#blocks[@]}" -gt 0 ]; do
        block_text=$(printf '%s\n\n' "${blocks[@]}")
        [ "${#block_text}" -le "$block_max" ] && break
        blocks=("${blocks[@]:1}")
        block_text=""
    done

    if [ "${#body}" -gt "$body_max" ]; then
        body="${body:0:$body_max}
[… corps tronqué à ${body_max} o]"
    fi

    # Nothing to render: empty string, so the caller leaves PROMPT untouched.
    [ -n "$body" ] || [ "${#blocks[@]}" -gt 0 ] || return 0

    # The header says WHAT TO DO with the block, not merely that the text
    # exists. A block labelled "context" with no reading instruction reads like
    # archive noise — the precedent is `ITERATION CONTEXT` below, which names
    # its own use. The rendered strings are French on purpose: they are content
    # addressed to the pilot, alongside a French ticket body and French operator
    # comments, not code commentary.
    printf '%s\n' \
        "CONTEXTE DU TICKET (senara-solutions/${repo}#${issue_num})" \
        "Le corps et les commentaires ci-dessous FONT PARTIE du ticket. Une consigne" \
        "opérateur, une correction de trajectoire ou un enrichissement de grooming y vit" \
        "aussi souvent dans un commentaire que dans le corps. Lis les deux avant d'agir." \
        ""

    if [ -n "$body" ]; then
        printf -- '--- corps du ticket ---\n%s\n\n' "$body"
    fi

    local omitted=$((total - ${#blocks[@]}))
    if [ "$omitted" -gt 0 ]; then
        printf '[%s commentaire(s) plus ancien(s) omis]\n\n' "$omitted"
    fi

    if [ -n "$block_text" ]; then
        printf '%s' "$block_text"
    fi
}

_set_up_worktree() {
    # --- Parse repo#number format ---
    # Matches: mika#214, mika-skills#8, mika-cloud#50, and an optional owner/
    # prefix (senara-solutions/mika#214). The owner prefix is stripped so REPO
    # is always the bare basename — dispatch-lib hardcodes the senara-solutions
    # owner for the gh call below. Normalizing here means an owner-qualified ref
    # is routed into worktree mode instead of silently falling through to
    # free-text mode (mika#1593). The match stays fully anchored, so genuine
    # free-text prompts with an embedded '#' still fall through as before.
    REPO=""
    ISSUE_NUM=""
    if grep -qE -- '^([a-zA-Z0-9_-]+/)?[a-zA-Z0-9_-]+#[0-9]+$' <<<"$PROMPT"; then
        REPO=$(printf '%s' "$PROMPT" | sed 's/#.*//' | sed 's#.*/##')
        ISSUE_NUM=$(printf '%s' "$PROMPT" | sed 's/.*#//')
    fi

    if [ -n "$REPO" ] && [ -n "$ISSUE_NUM" ]; then
        # --- repo#number mode: derive everything from the issue ---
        LOG_ID="$TASK_ID"

        # Defense-in-depth allowlist gate (mika#2062, follow-up of #2046).
        # Runs BEFORE SUB_REPO_DIR is resolved: the bare `.git` presence test
        # below would otherwise wave through any co-located checkout (e.g.
        # control-monitor, claude-pilot — spawn-CC-only per the 2026-08-29
        # operator decision), since those repos exist in the same workspace.
        # Fail closed, loudly and named, with the repo in a machine-readable
        # field, mirroring `repo_not_dispatchable` on the Rust side. This is a
        # structural gate, not a transient failure — retrying will not clear it.
        if ! _is_dispatchable_repo "$REPO"; then
            echo "Error: repo_not_dispatchable — 'senara-solutions/${REPO}' is not a repository the autonomous loop may dispatch into. Dispatchable: ${DISPATCHABLE_REPO_BASENAMES[*]}. This is a structural gate (mika#2046/#2062), not a transient failure; retrying will not clear it." >&2
            printf '{"error":"repo_not_dispatchable","repo":"senara-solutions/%s","reason":"repository outside the dispatch allowlist"}\n' "$REPO" >&2
            exit 1
        fi

        # Validate repo directory exists (mika-platform itself IS PLATFORM_DIR)
        if [ "$REPO" = "$PLATFORM_REPO_NAME" ]; then
            SUB_REPO_DIR="$PLATFORM_DIR"
        else
            SUB_REPO_DIR="$PLATFORM_DIR/$REPO"
        fi
        if [ ! -d "$SUB_REPO_DIR/.git" ] && ! [ -f "$SUB_REPO_DIR/.git" ]; then
            echo "Error: $SUB_REPO_DIR is not a git repository" >&2
            exit 1
        fi

        # Fetch issue — validates it exists and is open, gets labels + title + body
        # + comments. `comments` is fetched HERE, in the same call (mika#2178):
        # `state` is already read below for the issue-close gate, and a second
        # round trip would open a TOCTOU window between the state and the
        # comments — the same one /mika-groom-ticket closed at its step 5a.
        ISSUE_JSON=$(gh issue view "$ISSUE_NUM" --repo "senara-solutions/$REPO" --json state,title,labels,body,comments 2>/dev/null) || {
            echo "Error: Issue #${ISSUE_NUM} not found in senara-solutions/${REPO}. Aborting." >&2
            exit 1
        }

        ISSUE_STATE=$(printf '%s' "$ISSUE_JSON" | jq -r '.state')
        if [ "$ISSUE_STATE" = "CLOSED" ]; then
            # Auto-skip: PR merge (or any other close) raced ahead of the webhook-triggered
            # dispatch enqueue. This is an expected race, not a handler bug — deliver a
            # structured skip result via the canonical _deliver_callback() helper so
            # mika-dev's callback turn can recognise it as a no-op and the audit dashboard
            # can filter on status: "auto_skipped". See mika#988 for the failure mode.
            # Position on human-closes vs PR-closes: treated identically — see plan §Scope.
            #
            # Auto-skip rationale (mika#988):
            # On 2026-05-06 the autonomous loop stalled ~7h because this branch previously
            # did `exit 1`, causing the EXIT trap to wrap the error as HANDLER CRASH.
            # mika-dev read the crash envelope, posted a confirmation question, and idled.
            # The correct exit semantics for foreseeable races: exit 0 + structured JSON
            # delivered via _deliver_callback(). Reserve exit 1 for actual handler bugs.
            # Symptom sessions: callback-476caa1d-ef6d-4bac-a60c-a3c78f9a342d (failure),
            # 40a52d43-f186-4175-9c86-b998aafcf4bb (drift).
            RESULT=$(printf '{"status":"auto_skipped","reason":"issue_closed","issue":"senara-solutions/%s#%s","note":"Issue was already closed before dispatch fired. Presumed handled."}' "$REPO" "$ISSUE_NUM")
            _deliver_callback
            exit 0
        fi

        # Branch-name derivation is centralized in mika-platform/scripts/derive-branch-name.
        # See senara-solutions/mika-platform#58 for context on the drift class this eliminates.
        ISSUE_BODY=$(printf '%s' "$ISSUE_JSON" | jq -r '.body // empty')
        ISSUE_TITLE=$(printf '%s' "$ISSUE_JSON" | jq -r '.title')
        LABELS=$(printf '%s' "$ISSUE_JSON" | jq -r '[.labels[].name] | join(",")' 2>/dev/null)

        BRANCH=$("$PLATFORM_DIR/scripts/derive-branch-name" \
            --title "$ISSUE_TITLE" \
            --issue "$ISSUE_NUM" \
            --labels "$LABELS" \
            --body-callout "$ISSUE_BODY")

        # --- Gate: refuse a redundant dev-groom re-dispatch (mika#2012) ---
        #
        # A ticket whose plan is already committed on the dispatch branch does
        # not need grooming. Before this gate, mika-dev (an LLM) chose the
        # `skill` field with nothing deterministic behind it, so an already-
        # groomed ticket could be re-dispatched as dev-groom; the run re-derived
        # the plan, stacked a second body callout, and the ticket came back
        # around — 25 measured requeues across 5 tickets in 13 h, producing 6
        # branches containing only markdown.
        #
        # Exit semantics are mika#988's: _deliver_callback + exit 0. An `exit 1`
        # on a foreseeable condition is wrapped as HANDLER CRASH by the EXIT
        # trap; mika-dev then reads a crash envelope and idles (7 h stall,
        # 2026-05-06). This is a foreseeable condition, so it exits 0.
        # --- Désarmement: ce groom EST le refus de la porte de dispatch (mika#2811) ---
        #
        # Deux portes jugeaient la même question — « ce ticket est-il groomé ? »
        # — sur deux sources différentes : la porte de dispatch lit la BASE
        # (preuve `Outcome: PLAN_GROOMED`, mika#1620/#2287), l'auto-skip
        # ci-dessous lit le CORPS (les trois callouts). Quand elles divergent,
        # aucune des deux ne fait le travail : mesuré le 2026-10-19 sur #1381 et
        # #1959, cinq tâches `already_groomed` de deux minutes jusqu'à épuiser
        # le budget de re-drive de mika#2020. Le correctif de mika#2484 avait
        # déplacé la boucle sans la fermer.
        #
        # Une seule source de vérité pour la question qui a causé le refus : la
        # base. Quand le moteur a routé ici PARCE QUE la preuve manque, la
        # réponse du corps est non pertinente et l'auto-skip ne s'applique pas.
        #
        # La provenance est TRANSMISE, jamais recalculée (motif mika#2026) : le
        # Rust la connaît à l'étape 5, le shell ne peut pas et ne doit pas
        # devenir un troisième lecteur de l'état de grooming (mika#2158).
        #
        # Ce que le désarmement borne : il vaut pour CE dispatch seulement. La
        # passe réelle qui suit frappe la preuve (`_iterate_groom_loop`, bras
        # GROOMED, via `_set_outcome_line`), donc l'état change et le tour
        # suivant n'a plus de cause à transmettre. Le texte de cet appel n'est
        # PAS recopié ici : la cardinalité U3c de mika#2590 compte les sites par
        # littéral sur le fichier entier, donc une prose qui reproduit l'appel se
        # lit comme un second site d'estampille. L'objection
        # « re-grooming would stack a second body callout » de la note voisine
        # ne s'applique pas ici : `_write_canonical_callout` est idempotent
        # depuis mika#1271.
        #
        # Testé avant `_committed_plan_on_branch` à dessein : « ce groom a-t-il
        # été forcé ? » est à coût nul, la mesure du plan coûte du git.
        if [ "$SKILL" = "dev-groom" ] && [ -n "$GROOM_FORCE_CAUSE" ]; then
            # Un TROISIÈME nom, distinct de `dispatch_gate_groom_refused` et de
            # `dispatch_gate_groom_allowed_stale_callout` : chacun a sa
            # population, et réutiliser un nom rendrait celle-ci insoustractible
            # (mika#2012 U4, qui a créé le second pour cette raison exacte).
            # Émise sur le chemin SAIN, parce qu'un désarmement qu'on ne peut
            # pas observer n'est pas un désarmement, c'est un espoir
            # (mika#2293). Porte `cause=` pour que le `grep` sépare la
            # population nominale (`markers_without_proof`) de la panne de base
            # (`proof_unreadable`, régime attendu VIDE) — deux populations sous
            # un seul nom ne sont pas soustractibles (mika#2205).
            #
            # mika#2590 U5b — cette note ne CITE PAS le marqueur de convergence
            # en toutes lettres. La porte prouvait le grooming par une
            # sous-chaîne, donc le texte qui disait « ceci n'est pas une preuve »
            # EST devenu la preuve (2026-09-29, offset 651). Le lecteur Rust est
            # ancré depuis, mais la défense en profondeur reste, tenue par une
            # assertion de `test-dispatch-lib.sh`.
            echo "dispatch_gate_groom_forced_no_proof: repo=${REPO} issue=${ISSUE_NUM} branch=${BRANCH} cause=${GROOM_FORCE_CAUSE} — the engine routed here because the grooming proof is absent from the database; the body-callout auto-skip is disarmed for this dispatch so a real pass can mint it (mika#2811)" >&2
        elif [ "$SKILL" = "dev-groom" ]; then
            local existing_plan plan_provenance
            if existing_plan=$(_committed_plan_on_branch "$SUB_REPO_DIR" "$BRANCH" "$ISSUE_BODY" "$REPO" "$ISSUE_NUM"); then
                # mika#2034: say what was measured. The old wording asserted
                # "already committed on branch" for a blob the branch had merely
                # inherited from main — an attestation produced beside the thing
                # it attests.
                plan_provenance=$(_plan_provenance "$SUB_REPO_DIR" "$BRANCH" "$existing_plan")
                echo "dispatch_gate_groom_refused: repo=${REPO} issue=${ISSUE_NUM} branch=${BRANCH} plan=${existing_plan} — plan resolves on the branch (${plan_provenance}) and its header does not claim another ticket; re-grooming would loop (mika#2012, provenance mika#2034)" >&2
                # mika#2484 U5 — la note ne prescrit plus une route morte.
                # Elle disait « Dispatch dev-pilot to implement », et depuis
                # mika#2287 cette moitié mène droit à
                # `dispatch_grooming_not_verified` : la porte exige un callback
                # groom terminé portant une convergence, qu'aucun
                # `already_groomed` ne frappe — délibérément, une garde qui lit
                # sa preuve de la revendication ne peut pas la réfuter. Le geste
                # nommé ici est celui que `groom_provenance_verdict` nomme déjà
                # dans son champ `recovery`. Un texte de remède qui nomme une
                # route morte coûte un tour de boucle et une lecture.
                #
                # mika#2590 U5b — et cette note ne CITE plus le marqueur.
                # Elle le nommait en toutes lettres pour expliquer qu'aucune
                # preuve n'est frappée ; la porte prouvait le grooming par une
                # sous-chaîne, donc le texte qui disait « ceci n'est pas une
                # preuve » EST devenu la preuve (mika#2105, 2026-09-29 : offset
                # 651). La correction qui tient est le lecteur ancré côté Rust ;
                # celle-ci est une défense en profondeur, et elle est tenue par
                # une assertion de `test-dispatch-lib.sh` — sans quoi un futur
                # éditeur recopie la phrase depuis ce commentaire même.
                #
                # mika#2811 — et le GESTE prescrit n'est plus le premier.
                # Ce bras ne se lit plus que sans provenance de refus, donc sur
                # un groom demandé par un tour LLM (flux opérateur mika#1173).
                # Le chemin de boucle, lui, porte désormais la cause et désarme
                # cet auto-skip : y repasser suffit, et le retrait à la main du
                # plan et des callouts est devenu du travail opérateur pour
                # rien. Il reste nommé en second, parce qu'il marche toujours et
                # qu'il est la seule issue si l'on ne veut pas rendre le ticket
                # à la boucle. L'ordre des deux phrases EST le correctif.
                RESULT=$(printf '{"status":"auto_skipped","reason":"already_groomed","issue":"senara-solutions/%s#%s","branch":"%s","plan":"%s","provenance":"%s","note":"The plan named by this ticket resolves on the dispatch branch (%s) and its header does not claim a different ticket. Re-grooming would re-derive it and stack a second body callout. Do NOT dispatch dev-pilot: since mika#2287 the provenance gate refuses it with dispatch_grooming_not_verified unless a completed groom callback carries a convergence verdict, and this skip mints none. Cheapest route back: hand the ticket to the loop (re-apply the ready label). Since mika#2811 the dispatch gate refusal travels to dev-groom carrying its reason, which disarms this very auto-skip, so the groom runs a real pass and mints the proof with the plan left exactly where it is. By hand also works, and is the only route if you keep the ticket out of the loop: remove the plan from the branch AND the grooming callouts from the issue body, then let the loop re-groom it."}' \
                    "$REPO" "$ISSUE_NUM" "$BRANCH" "$existing_plan" "$plan_provenance" "$plan_provenance")
                _deliver_callback
                exit 0
            elif _extract_plan_path "$ISSUE_BODY" >/dev/null 2>&1; then
                # mika#2608 phase 2 — CE SITE DÉLÈGUE AUSSI.
                #
                # Le `grep -qE` retiré posait une question booléenne de présence,
                # et le canal y répond SANS une ligne de code neuve : la
                # distinction 0/1 de `mika plan-callout` EST la réponse. Aucune
                # sous-commande, aucun drapeau. Le chemin rendu est jeté
                # (`>/dev/null`) parce que ce site n'en veut pas — il ne décide
                # rien, il journalise.
                #
                # Le code `≥2` est traité comme `1` ICI, et c'est cohérent : les
                # deux disent « pas de ligne à écrire ». Le refus n'est pas perdu
                # pour autant — `_extract_plan_path` le nomme déjà sur stderr, et
                # ce site-là ne décidant rien, il n'a pas de disposition à
                # inverser. Le `2>&1` ne masque donc pas le diagnostic du canal,
                # il évite seulement que le refus du canal se mêle à la ligne de
                # journal que cette branche existe pour écrire.
                #
                # La population de cette ligne se RÉTRÉCIT : un callout nommant
                # autre chose qu'un `docs/plans/` ne l'émet plus. C'est un
                # changement de JOURNAL seulement, et il va dans le sens de la
                # justesse — un callout qui ne nomme pas un plan n'est pas un
                # « stale callout », c'est un callout malformé. Ce site ne devient
                # PAS une porte et le `elif` garde sa place dans la chaîne :
                # élargir sa disposition serait un changement de comportement
                # moteur habillé en migration.
                #
                # Grooming is ALLOWED here — the gate correctly declined to fire
                # because no plan is committed on the branch. But this is not a
                # first grooming either: the body claims a plan that isn't there
                # (never pushed, deleted, or the path drifted). Left silent, a
                # second grooming of the same ticket is indistinguishable from a
                # first one, which is how #2012 ran three hours unnoticed. Say so
                # in terms distinct from the refusal, so a `grep` separates the
                # two populations (mika#2012 U4).
                echo "dispatch_gate_groom_allowed_stale_callout: repo=${REPO} issue=${ISSUE_NUM} branch=${BRANCH} — issue body carries a Plan callout but no plan file is committed on the branch; re-grooming proceeds (mika#2012)" >&2
            fi
        fi

        # mika#2155: claim the ticket for the loop BEFORE the first mutation
        # below — the fetch, the non-canonical worktree removal, the
        # `worktree add`. Placed after every no-dispatch exit above (closed
        # issue, redundant groom) so a dispatch that never happens never claims,
        # and skipped on a dry run for the same reason. `|| true`: AC2, the
        # label is a signal, not a barrier. ISSUE_SEAT_CLAIMED is set even when
        # the stamp failed: it means "this dispatch went past its no-dispatch
        # exits", not "the write succeeded" — the EXIT trap releases on it.
        if [ "$DRY_RUN" != "true" ] && [ "$DRY_RUN" != "1" ]; then
            _stamp_issue_seat "$REPO" "$ISSUE_NUM" "$LABELS" || true
            ISSUE_SEAT_CLAIMED=1
        fi

        # Sync main before branching to avoid stale worktrees.
        git -C "$SUB_REPO_DIR" fetch origin main 2>/dev/null || true

        # Worktree path is centralized in mika-platform/scripts/derive-worktree-path
        #
        # mika#1943 — la racine. Le code de sortie n'était pas vérifié, et ce
        # fichier n'a ni `set -e` ni `set -u` : un script absent (il vit dans
        # mika-platform, un AUTRE dépôt, donc son absence n'est pas une
        # hypothèse d'école) ou en échec rendait une chaîne vide qui se
        # propageait en silence jusqu'à la comparaison d'égalité ci-dessous —
        # laquelle ÉLIT une cible de suppression — puis jusqu'aux deux
        # `worktree remove --force`.
        #
        # Le `|| WORKTREE_DIR=""` efface délibérément toute sortie produite par
        # un appel qui a échoué : un script qui sort non-zéro en ayant tout de
        # même imprimé quelque chose n'a rien prouvé, et c'est le sens sûr.
        # Abandonner le dispatch est le bon arbitrage — il n'y a rien à faire
        # sans worktree, et `return 1` est déjà la sortie d'échec de cette
        # fonction (cf. `worktree_setup_failed` plus bas).
        WORKTREE_DIR=$("$PLATFORM_DIR/scripts/derive-worktree-path" --branch "$BRANCH" --repo "$REPO") || WORKTREE_DIR=""
        if [ -z "$WORKTREE_DIR" ]; then
            echo "[dispatch-lib] worktree_path_derivation_failed: branch=$BRANCH repo=$REPO script=$PLATFORM_DIR/scripts/derive-worktree-path — aborting rather than propagating an empty path to a removal site (mika#1943)" >&2
            return 1
        fi

        # --- Porte de reprise de branche (mika#2976) ---
        #
        # Le raisonnement, les deux prédicats et l'asymétrie de la non-mesure
        # vivent sur `_branch_reuse_verdict` ; la correspondance verdict → action
        # et la ligne greppable sur `_branch_reuse_gate`. Ce qui se décide ICI,
        # c'est le PLACEMENT, et ses deux bornes portent chacune leur conséquence.
        #
        # APRÈS le `git fetch origin main` ci-dessus : sans lui `origin/main` est
        # périmé, et P2 compterait comme non fusionné ce qui vient d'atterrir —
        # soit la halte de l'AC3 sur la population même que cette porte doit
        # réinitialiser.
        #
        # AVANT le nettoyage du relic non canonique, et pas seulement avant le
        # bloc reprise-ou-création. La halte de l'AC3 affirme « nothing was
        # removed, nothing was stashed » : placée après, un relic aurait déjà été
        # retiré et stashé, et le message mentirait sur son propre effet. Le prix
        # de ce choix est NOMMÉ plutôt que caché — une branche à la fois périmée
        # ET checked out à un chemin non canonique voit son `branch -f` refusé
        # par git, la réinitialisation rend non-zéro, et on retombe sur le
        # `REBASE_CONFLICT` d'aujourd'hui. C'est la même asymétrie bruyante-
        # plutôt-que-destructrice que partout ailleurs dans cette porte.
        #
        # INCONDITIONNEL, et pas restreint à `dev-groom` : le défaut est dans la
        # dérivation de BASE, et `dev-pilot` dérive la même branche par la même
        # fonction. Un vol 2 d'implémentation sur un ticket à PR mergée prend
        # exactement le même mur ; restreindre au groom bornerait la correction à
        # la moitié de sa population pour aucun gain.
        # `exit 1` et non `return 1`, comme la garde de rebase cinquante lignes
        # plus bas : `RESULT` est posé, et c'est la sortie du processus qui le
        # fait remonter au callback. Un `return 1` ici retomberait dans le mode
        # texte-libre et le dispatch repartirait sans worktree.
        if ! _branch_reuse_gate "$SUB_REPO_DIR" "$REPO" "$BRANCH" "$WORKTREE_DIR" "$ISSUE_NUM"; then
            exit 1
        fi

        # --- Pre-flight: detect and clean up non-canonical worktree paths (mika#1472) ---
        # Before the canonical dashed-path collision check below, detect if the target
        # branch is already checked out at a DIFFERENT (non-canonical) worktree path —
        # e.g. a slashed-path relic from before the derive-worktree-path invariant
        # (worktree_path_slug == sanitize(branch_ref)). If found, stash any dirty state
        # (mirroring _clean_worktree_for_rebase's discipline from mika#1414) and remove
        # the relic so the subsequent worktree add can proceed on the canonical path.
        local existing_wt
        existing_wt=$(git -C "$SUB_REPO_DIR" worktree list --porcelain 2>/dev/null \
            | awk -v b="refs/heads/$BRANCH" '/^worktree / {wt = substr($0, 10)} $0 == "branch " b {print wt; exit}')
        # mika#1943: `$WORKTREE_DIR` en tête, et non vide. C'est la comparaison
        # qui ÉLIT la cible du `worktree remove --force` ci-dessous : avec un
        # côté vide, TOUT worktree existant devient « non canonique ». La racine
        # ci-dessus rend le cas inatteignable ; on pose quand même le terme,
        # parce qu'une garde qui dépend d'un seul point de contrôle en amont
        # n'est pas une garde.
        if [ -n "$WORKTREE_DIR" ] && [ -n "$existing_wt" ] && [ "$existing_wt" != "$WORKTREE_DIR" ]; then
            echo "[dispatch-lib] pre-flight: branch $BRANCH is checked out at non-canonical path $existing_wt (canonical: $WORKTREE_DIR); cleaning up relic" >&2
            # mika#2976: le geste — stash, capture du SHA, indice de récupération
            # nommant le worktree CANONIQUE (mika#2449), garde mika#1943 —
            # vit désormais à un seul endroit. Le troisième argument est
            # `$WORKTREE_DIR` et non `$existing_wt` : c'est l'invariant mika#2449,
            # et il est maintenant porté par un argument nommé.
            # Sur refus de la garde on ne supprime pas : le `worktree add` plus bas
            # échouera alors bruyamment (`worktree_setup_failed`), ce qui est le bon
            # sens de l'asymétrie — un worktree résiduel contre une suppression
            # irréversible.
            _stash_and_remove_worktree "$SUB_REPO_DIR" "$existing_wt" "$WORKTREE_DIR" "$BRANCH" set_up_worktree_relic || true
        fi

        # Reuse existing worktree if valid
        #
        # mika#2976 : une branche réinitialisée ne reprend JAMAIS un worktree.
        # `_reset_spent_branch` vient de retirer celui-ci, donc le terme est
        # normalement déjà faux ; on le pose quand même, parce que le retrait
        # final est un `|| true` et qu'une garde qui dépend d'un point de
        # contrôle en amont n'est pas une garde (même raisonnement que mika#1943
        # trente lignes plus haut).
        if [ "${BRANCH_SPENT:-0}" != "1" ] && [ -d "$WORKTREE_DIR" ] && git -C "$WORKTREE_DIR" rev-parse --git-dir >/dev/null 2>&1; then
            git -C "$WORKTREE_DIR" checkout "$BRANCH" 2>/dev/null || true
        else
            # mika#1943: nettoyage d'une entrée de registre périmée avant le
            # `worktree add`. Sur refus on saute la suppression et on laisse le
            # `add` décider : s'il échoue, il le dit (`worktree_setup_failed`).
            if _assert_removable_worktree_path "$WORKTREE_DIR" set_up_worktree_stale; then
                git -C "$SUB_REPO_DIR" worktree remove --force "$WORKTREE_DIR" 2>/dev/null || true
            fi
            # mika#1311: when origin/$BRANCH already exists from a prior
            # successful dispatch, base the worktree on it (preserves prior
            # history) rather than creating a fresh local branch from
            # origin/main. Without this, re-dispatches after origin/main
            # advances past the prior groom diverge silently — the new
            # local branch has one commit on new main, the remote has the
            # prior groom on older main, and the post-flight push fails
            # with `branch is behind its remote counterpart`. The LLM
            # then correctly escalates to operator (status=blocked) but
            # the queue stays wedged. The downstream BEHIND-block rebases
            # onto origin/main and mika#784's _check_duplicate_commits
            # handles cherry-mark dedup of any merged-but-still-present
            # commits — so basing on origin/$BRANCH first and rebasing
            # afterward composes cleanly with the existing flow.
            # Stderr capture for dual-failure diagnostic (mika#1472 U2).
            # Each worktree add attempt captures stderr to a temp file; on
            # dual-failure, both are emitted as a structured worktree_setup_failed:
            # diagnostic so the operator sees WHY instead of a silent exit-128 trap.
            local wt_err_1="/tmp/wt-add-1-err.$$" wt_err_2="/tmp/wt-add-2-err.$$"
            local wt_add_ok=0
            # mika#2626: ce site posait DÉJÀ la bonne question — c'est l'autre
            # moitié qui en déduisait la réponse d'une ref locale. Il délègue
            # maintenant au lecteur unique, sans changer de valeur de vérité :
            # l'issue indéterminée (rc 2, le distant n'a pas répondu) rend `if`
            # faux, exactement comme l'échec en rc 128 d'`ls-remote --exit-code`
            # le faisait ici, donc on retombe sur origin/main comme avant.
            if [ "${BRANCH_SPENT:-0}" = "1" ]; then
                # mika#2976 — TROISIÈME BRAS EXPLICITE, et non le repli du `-b`.
                #
                # `$BRANCH` vient d'être réinitialisée sur `origin/main`, et elle
                # EXISTE : les deux bras ci-dessous commencent par
                # `worktree add -b "$BRANCH"`, qui échoue pour cette raison, et
                # c'est leur seconde tentative — écrite pour le diagnostic de
                # double échec de mika#1472, pas pour nous — qui ferait la bonne
                # chose. Hériter la correction d'un repli, c'est la perdre au
                # premier refactor de ce repli.
                #
                # Et sur le bras distant, la PREMIÈRE tentative part de
                # `origin/$BRANCH` : la tête périmée, celle dont le rejeu est le
                # défaut du ticket. Si elle réussissait — un `-b` sur une branche
                # que la réinitialisation aurait échoué à poser — le dispatch
                # repartirait exactement sur le mur qu'on vient de retirer.
                if git -C "$SUB_REPO_DIR" worktree add "$WORKTREE_DIR" "$BRANCH" 2>"$wt_err_1"; then
                    wt_add_ok=1
                fi
            elif _remote_branch_exists "$SUB_REPO_DIR" "$BRANCH"; then
                git -C "$SUB_REPO_DIR" fetch origin "$BRANCH" 2>/dev/null || true
                if git -C "$SUB_REPO_DIR" worktree add -b "$BRANCH" "$WORKTREE_DIR" "origin/$BRANCH" 2>"$wt_err_1"; then
                    wt_add_ok=1
                elif git -C "$SUB_REPO_DIR" worktree add "$WORKTREE_DIR" "$BRANCH" 2>"$wt_err_2"; then
                    wt_add_ok=1
                fi
            else
                if git -C "$SUB_REPO_DIR" worktree add -b "$BRANCH" "$WORKTREE_DIR" origin/main 2>"$wt_err_1"; then
                    wt_add_ok=1
                elif git -C "$SUB_REPO_DIR" worktree add "$WORKTREE_DIR" "$BRANCH" 2>"$wt_err_2"; then
                    wt_add_ok=1
                fi
            fi
            if [ "$wt_add_ok" -eq 0 ]; then
                echo "[dispatch-lib] worktree_setup_failed: branch=$BRANCH path=$WORKTREE_DIR" >&2
                echo "  attempt 1 (with -b): $(cat "$wt_err_1" 2>/dev/null)" >&2
                echo "  attempt 2 (without -b): $(cat "$wt_err_2" 2>/dev/null)" >&2
                rm -f "$wt_err_1" "$wt_err_2"
                return 1
            fi
            rm -f "$wt_err_1" "$wt_err_2"
        fi

        # mika#2249 D1: declare the worktree to the engine.
        #
        # The engine's silent-stall reaper needs to know where this dispatch is
        # writing, and this is the ONLY place that knows: WORKTREE_DIR comes from
        # `scripts/derive-worktree-path`, and re-deriving it on the Rust side is
        # the duplication mika-platform#58 closed. The engine pre-created the
        # declaration file's directory and passed its path in
        # MIKA_DISPATCH_WORKTREE_FILE; one line lands there, no new channel.
        #
        # Written after the whole reuse-or-create block, not only after a fresh
        # `worktree add`: a re-dispatch onto an existing worktree is exactly as
        # capable of stalling silently, and skipping it there would leave the
        # most-repeated dispatches unwatched.
        #
        # Every failure is silent by design. An undeclared dispatch is invisible
        # to the reaper — which is the safe direction — and a dispatch that
        # aborted because it could not write a diagnostic file would trade a
        # missed detection for a broken loop.
        if [ -n "${MIKA_DISPATCH_WORKTREE_FILE:-}" ]; then
            if printf '%s\n' "$WORKTREE_DIR" > "$MIKA_DISPATCH_WORKTREE_FILE" 2>/dev/null; then
                echo "[dispatch-lib] dispatch_worktree_declared: $WORKTREE_DIR -> $MIKA_DISPATCH_WORKTREE_FILE (mika#2249)" >&2
            else
                echo "[dispatch-lib] dispatch_worktree_declare_failed: could not write $MIKA_DISPATCH_WORKTREE_FILE; this dispatch will not be watched for a silent stall (mika#2249)" >&2
            fi
        fi

        # mika#2123 kept this rebase deliberately, and it is worth saying why: the
        # promotion-time gate added in `auto_pull` has no checkout, so it only
        # ever *measures*. This is still the only place anything is rebased.
        #
        # Every outcome is emitted under one greppable `rebase_gate` key, because
        # the question the gate cannot answer from its own side — is the loop
        # still refreshing anything, or has the gate grown so strict that nothing
        # reaches here? — needs a number. A gate refusing everything and a world
        # with nothing left to refresh look identical from this side without it.
        #
        # The rationale sits ABOVE the anchor line on purpose: test 12g reads the
        # region from `Rebase-or-abort guard` to the first `fi`, and both the
        # comment length and any extra `if` block in between would silently
        # shrink what that guard can see.
        #
        # Rebase-or-abort guard
        BEHIND=$(git -C "$WORKTREE_DIR" rev-list --count HEAD..origin/main 2>/dev/null || echo 0)
        if [ "$BEHIND" -gt 0 ]; then
            # mika#1414: guarantee a clean tree before rebase on the resume path —
            # a reused worktree can carry dirty state (dominant case: a stale
            # .claude/commands/mika.md from `make deploy`) that would otherwise
            # abort the rebase with a misleading REBASE_CONFLICT and re-block the
            # task. Rationale + tier design live in _clean_worktree_for_rebase.
            _clean_worktree_for_rebase "$WORKTREE_DIR"

            # Capture rebase stderr instead of discarding to /dev/null (mika#1364 AC#4).
            local rebase_err
            rebase_err=$(mktemp "${TMPDIR:-/tmp}/dispatch-lib-rebase-err.XXXXXX")
            if git -C "$WORKTREE_DIR" rebase origin/main 2>"$rebase_err"; then
                echo "Rebased ${BRANCH} onto origin/main (${BEHIND} commits caught up)." >&2
                echo "[dispatch-lib] rebase_gate: branch=${BRANCH} behind=${BEHIND} ran=1 result=ok" >&2
                rm -f "$rebase_err"
            else
                # Capture conflict list and rebase reason BEFORE --abort resets the index.
                CONFLICTS=$(git -C "$WORKTREE_DIR" diff --name-only --diff-filter=U 2>/dev/null | tr '\n' ' ')
                local rebase_reason rebase_mode
                rebase_reason=$(cat "$rebase_err" 2>/dev/null | head -20)
                if [ -n "$CONFLICTS" ]; then
                    rebase_mode="conflict"
                else
                    rebase_mode="other"
                fi
                git -C "$WORKTREE_DIR" rebase --abort 2>/dev/null || true
                rm -f "$rebase_err"
                echo "[dispatch-lib] rebase_gate: branch=${BRANCH} behind=${BEHIND} ran=1 result=${rebase_mode}" >&2
                RESULT="STATUS=REBASE_CONFLICT
Branch ${BRANCH} is ${BEHIND} commits behind origin/main.
Rebase failure mode: ${rebase_mode}
Conflicted files: ${CONFLICTS:-<none>}
Rebase stderr: ${rebase_reason:-<empty>}
Resolve manually before re-dispatching ${REPO}#${ISSUE_NUM}."
                exit 1
            fi
        else
            echo "[dispatch-lib] rebase_gate: branch=${BRANCH} behind=0 ran=0 result=skipped" >&2
        fi

        # Seed the gitignored .claude/ config into the worktree (relay config
        # copied; permission allowlist BUILT).
        mkdir -p "$WORKTREE_DIR/.claude"
        # The relay config is not an allowlist, and the `--relay-config` of
        # CWD_ARGS below depends on it: it stays a copy.
        cp "$PLATFORM_DIR/.claude/claude-pilot.json" "$WORKTREE_DIR/.claude/" 2>/dev/null || true
        # mika#3030 : l'allowlist est CONSTRUITE, jamais copiée. Un `cp` ici
        # rendrait au worktree les jokers de famille de l'opérateur, et avec eux
        # le court-circuit de `can_use_tool` qui a ouvert mika#3024 sans ligne
        # de décision.
        _seed_worktree_settings_allowlist "$PLATFORM_DIR" "$WORKTREE_DIR"
        # Seed meta-repo orchestration slash commands for the inner session.
        # Invariants (no-clobber of the worktree's tracked commands; clean git
        # status) live in _seed_worktree_slash_commands (mika#1173, #1255, #1415).
        #
        # Snapshot semantics: the copy is taken at worktree-creation time; a
        # platform-root command edited mid-session is not picked up. Acceptable
        # because worktrees are short-lived and mid-session command edits
        # violate slug-immutability (mika#844).
        _seed_worktree_slash_commands "$PLATFORM_DIR" "$WORKTREE_DIR"
        # mika#2548: a designated, empty, git-excluded scratch dir for the pilot.
        _seed_pilot_scratch_dir "$WORKTREE_DIR"

        CWD_ARGS="--cwd $WORKTREE_DIR"
        if [ -f "$WORKTREE_DIR/.claude/claude-pilot.json" ]; then
            CWD_ARGS="$CWD_ARGS --relay-config $WORKTREE_DIR/.claude/claude-pilot.json"
        elif [ -f "$PLATFORM_DIR/.claude/claude-pilot.json" ]; then
            CWD_ARGS="$CWD_ARGS --relay-config $PLATFORM_DIR/.claude/claude-pilot.json"
        fi

        # The prompt becomes the QUALIFIED issue reference.
        # Must use `${REPO}#${ISSUE_NUM}` (not bare `#${ISSUE_NUM}`) — see mika#138.
        PROMPT="${REPO}#${ISSUE_NUM}"

        # Append iteration context if provided
        if [ -n "$ITERATION_CTX" ]; then
            ITERATION_CTX=$(printf '%s' "$ITERATION_CTX" | head -c 4096)
            PROMPT=$(printf '%s#%s\n\nITERATION CONTEXT:\n%s' "$REPO" "$ISSUE_NUM" "$ITERATION_CTX")
        fi

        # --- mika#2108 : le pilote est SITUÉ avant de lire le corps du ticket ---
        #
        # La fenêtre est étroite et chacune de ses deux bornes porte sa
        # conséquence nommée :
        #
        #  - APRÈS le branchement ITERATION_CTX ci-dessus. Ce branchement
        #    RÉASSIGNE PROMPT depuis zéro au lieu d'y appendre (invariant 1 de
        #    mika#2178, juste en dessous) : injecter avant lui perd le bloc en
        #    SILENCE à chaque itération.
        #  - AVANT l'injection de TICKET_CONTEXT ci-dessous. C'est toute la
        #    fonction du bloc : les chemins hôte du ticket arrivent là, et un
        #    avertissement qui les suit CONSOLE au lieu d'inoculer. Déplacer
        #    cette ligne après elles fait rougir
        #    tests/test_pilot_orientation_block.sh (AC2 via AC4).
        #
        # Inconditionnelle : tout pilote de tout dépôt court dans le même bac à
        # sable, groomeur comme implémenteur. La PREMIÈRE LIGNE de PROMPT reste
        # exactement `<repo>#<num>` — on appende à un PROMPT qui commence déjà
        # par la référence (contrat mika#138, invariant 2 ci-dessous).
        PROMPT=$(printf '%s\n\n%s' "$PROMPT" "$(_pilot_orientation_rule "$WORKTREE_DIR" "$PLATFORM_DIR" "$SUB_REPO_DIR")")

        # --- mika#2178: the ticket text reaches the pilot ---
        #
        # Three position invariants hold this site in place; each has a named
        # consequence if violated.
        #
        #  1. AFTER the ITERATION_CTX branch above. That branch REASSIGNS PROMPT
        #     from scratch instead of appending to it, so injecting before it
        #     drops the context silently on every iteration.
        #  2. AFTER the anchored repo#N parse at the top of this function
        #     (`^([a-zA-Z0-9_-]+/)?[a-zA-Z0-9_-]+#[0-9]+$`). Injecting before it
        #     makes the regex miss, dispatch falls through to free-text mode and
        #     NO worktree is created. First-order regression.
        #  3. INSIDE _set_up_worktree, therefore before _detect_plan_on_branch
        #     and _handle_dry_run. The entry command is not arbitrated yet at
        #     this point, which is exactly what gives both entry paths
        #     (`/ce-work <plan>` and `/mika`) the same context with no
        #     conditional branch — and what makes the result observable in the
        #     dry-run JSON `prompt` field without launching a model.
        #
        # The FIRST LINE of PROMPT stays exactly `<repo>#<num>`: the mika#138
        # contract and invariant 2 both depend on it.
        #
        # Duplication on the no-callout path is deliberate: `.claude/commands/
        # mika.md` re-fetches the body there, so it arrives twice. Bounded cost
        # (≤ 16 KiB) against one rule — "the pilot always has the ticket text" —
        # with no conditional on an entry command that does not exist yet. A
        # conditional would buy a few kilobytes and pay in asymmetry between the
        # two paths, which is the very defect class this closes.
        local TICKET_CONTEXT
        TICKET_CONTEXT=$(printf '%s' "$ISSUE_JSON" | _render_ticket_context "$REPO" "$ISSUE_NUM")
        if [ -n "$TICKET_CONTEXT" ]; then
            PROMPT=$(printf '%s\n\n%s' "$PROMPT" "$TICKET_CONTEXT")
        fi

        # --- mika#2211: the PR-body containment rule reaches the pilot ---
        #
        # The rule belongs HERE and not only in a `.claude/commands/mika.md`,
        # because this is the one channel every pilot of every repo reads. The
        # pilot is launched with exactly two inputs (see `_run_pilot_sandboxed
        # claude-pilot … --command "$ENTRY_COMMAND" … -- "$PROMPT"`): the entry
        # command, resolved from the TARGET repo's worktree, and this PROMPT.
        # `skills/bundled/self-dev/system_prompt.md` is mika-dev's own system
        # prompt and never reaches the pilot process — a guard placed there
        # alone would be decorative for the failure it is meant to close. So
        # `mika`'s command file carries the canonical form (mika#2211 AC1),
        # mika-dev's prompt carries the rule for what IT composes (AC2), and
        # this line is what covers `mika-cloud` / `mika-skills`, whose command
        # files still hold the pre-fix inline instruction.
        #
        # Appended AFTER the ticket context, so the same three position
        # invariants documented above still hold, and the FIRST LINE of PROMPT
        # is still exactly `<repo>#<num>` (the mika#138 contract).
        PROMPT=$(printf '%s\n\n%s' "$PROMPT" "$_PR_BODY_CONTAINMENT_RULE")

        # --- mika#2548: the scratch rule reaches the pilot ---
        #
        # Unconditional, same channel and same reasoning as mika#2211 above. It
        # sits AFTER that injection (so the position invariants of mika#2178 and
        # the `<repo>#<num>` first line still hold) and BEFORE the conditional
        # Fire-Disposition block below, which must stay the most recent line a
        # groomer reads.
        PROMPT=$(printf '%s\n\n%s' "$PROMPT" "$_PILOT_SCRATCH_RULE")

        # --- mika#2306: la prescription Fire-Disposition atteint le groomeur ---
        #
        # Conditionnée au skill, à la différence des trois injections ci-dessus.
        # Celles-là sont inconditionnelles et ont raison de l'être — le corps du
        # ticket, la règle de corps de PR (mika#2211) et la règle du scratch
        # (mika#2548) servent tout pilote. Celle-ci
        # s'adresse à qui ÉCRIT un plan ; l'injecter pour `dev-pilot` serait du
        # bruit dans le prompt d'un pilote qui n'en écrit pas. La condition est
        # donc à écrire explicitement, jamais à hériter du voisin : la copier
        # sans elle est exactement l'écart que le contrôle négatif T3 attrape.
        #
        # Appendue APRÈS les trois autres, donc les trois invariants de position
        # documentés plus haut tiennent toujours et la PREMIÈRE LIGNE de PROMPT
        # reste exactement `<repo>#<num>` (contrat mika#138, invariant 2).
        # --- mika#2636: la prescription de taille atteint le groomeur ---
        #
        # Même condition et même raison que mika#2306 juste au-dessus — elle
        # s'adresse à qui ÉCRIT un plan, donc l'injecter pour `dev-pilot` serait
        # du bruit dans le prompt d'un pilote qui n'en écrit pas. La condition
        # est écrite explicitement, jamais héritée du voisin : la copier sans
        # elle est exactement l'écart que le contrôle négatif S13 attrape.
        #
        # Appendue APRÈS celle de mika#2306, et c'est PORTANT : elle devient la
        # règle la plus récente que lit un groomeur, et le commentaire de
        # `_PILOT_SCRATCH_RULE` dit que la récence est le seul levier d'une règle
        # en fin d'un prompt de 16 KiB. S13 tient l'ordre.
        #
        # mika#2693 — le groomeur reçoit la borne DÉJÀ CALCULÉE pour le plafond
        # de SON ticket, pas la formule. Les labels sont ici, le groomeur ne les
        # a pas, et `_pilot_max_turns` est le lecteur unique de leur table
        # (mika#2542 AC5) : la résolution se fait donc à CE site, sur la même
        # invocation logique que sa lecture, et le résultat part en texte.
        #
        # mika#3122 — l'interdit de trancher une décision réservée à l'opérateur
        # part EN DERNIER, et ce n'est pas un choix de confort : le défaut qu'il
        # ferme a été produit PAR LA LECTURE des deux règles juste au-dessus
        # (journal de révision du 17/11, qui les cite). Une qualification placée
        # avant ce qu'elle qualifie ne se lit que comme une nuance ; placée
        # après, elle est la dernière chose lue avant l'écriture du plan. Même
        # condition et même raison que ses deux voisines — elle s'adresse à qui
        # ÉCRIT un plan, et l'injecter pour `dev-pilot` serait du bruit. L'ordre
        # est épinglé par OR2, de sorte qu'un futur ajout qui la déplacerait
        # rougisse au lieu de la désarmer en silence.
        if [ "$SKILL" = "dev-groom" ]; then
            PROMPT=$(printf '%s\n\n%s' "$PROMPT" "$_FIRE_DISPOSITION_RULE")
            _pilot_max_turns "${LABELS:-}"; _plan_size_rule "$_PILOT_MAX_TURNS"
            PROMPT=$(printf '%s\n\n%s' "$PROMPT" "$_PLAN_SIZE_RULE")
            PROMPT=$(printf '%s\n\n%s' "$PROMPT" "$_OPERATOR_RESERVED_RULE")
        fi

        # Save pre-run HEAD SHA for post-flight diff check
        PRE_RUN_HEAD=$(git -C "$WORKTREE_DIR" rev-parse HEAD 2>/dev/null || true)
        # Save pre-run remote HEAD for the pilot push guard (mika#1318), and
        # the STATE that qualifies it (mika#3128).
        #
        # DEUX globaux, et pas un champ à double sens. `PRE_RUN_REMOTE_HEAD`
        # était vide dans DEUX cas — la branche n'est pas sur le distant, et
        # l'`ls-remote` n'a pas répondu — et la garde, qui n'a que ce champ, ne
        # pouvait pas distinguer « je n'ai pas lu » de « il n'y avait rien » :
        # un échec réseau d'avant-vol lui faisait lire « la branche est apparue
        # pendant le vol ⇒ violation » sur une branche présente depuis le
        # début. Un état glissé dans le champ SHA (`"<unread>"`) aurait fermé le
        # trou en rouvrant le même motif : un champ qui porte parfois un SHA et
        # parfois un mot est exactement ce qui a fait écrire `post_remote=<none>`
        # dans une phrase qui parlait de push (#3004). L'état est donc un global
        # NOMMÉ, et le champ SHA ne porte qu'un SHA ou rien.
        #
        # La mesure passe par le lecteur unique de l'existence distante
        # (`_remote_branch_exists`, mika#2626), qui publie aussi le SHA depuis
        # mika#3128 : UN seul appel pour les deux faits, ici comme dans la
        # garde.
        local _pre_remote_rc=0
        _remote_branch_exists "$WORKTREE_DIR" "$BRANCH" || _pre_remote_rc=$?
        case "$_pre_remote_rc" in
            0) PRE_RUN_REMOTE_STATE="present"; PRE_RUN_REMOTE_HEAD="$REMOTE_BRANCH_SHA" ;;
            1) PRE_RUN_REMOTE_STATE="absent";  PRE_RUN_REMOTE_HEAD="" ;;
            *) PRE_RUN_REMOTE_STATE="unread";  PRE_RUN_REMOTE_HEAD="" ;;
        esac
    else
        # --- Free-text mode: pass prompt as-is, no worktree ---
        PRE_RUN_HEAD=""
        PRE_RUN_REMOTE_HEAD=""
        # mika#3128 — posé vide, et la garde traite le vide comme « non
        # mesurée » : un état non initialisé n'accuse personne. C'est une
        # ceinture et non le terme portant — la garde sort de toute façon plus
        # tôt, sur l'absence de worktree — mais l'écrire explicitement est ce
        # qui empêche le prochain lecteur de déduire un état d'un champ vide.
        PRE_RUN_REMOTE_STATE=""
        LOG_ID="$TASK_ID"
        CWD_ARGS="--cwd $PLATFORM_DIR"

        if [ -n "$ITERATION_CTX" ]; then
            echo "Warning: iteration_context provided but prompt is not in repo#number format — ignoring" >&2
        fi
    fi
}

_handle_dry_run() {
    if [ "$DRY_RUN" = "true" ] || [ "$DRY_RUN" = "1" ]; then
        if [ -n "$REPO" ] && [ -n "$ISSUE_NUM" ]; then
            jq -n --arg repo "$REPO" --argjson issue "$ISSUE_NUM" --arg branch "$BRANCH" \
                --arg worktree "$WORKTREE_DIR" --arg prompt "$PROMPT" \
                --arg entry_command "$ENTRY_COMMAND" \
                '{dry_run:true, repo:$repo, issue:$issue, branch:$branch, worktree_dir:$worktree, prompt:$prompt, entry_command:$entry_command}'
            # mika#1943: cinquième site destructif, absent de la table du plan et
            # trouvé à la lecture. L'invariant du Product Contract porte sur
            # *tout* site de suppression, pas sur la liste énumérée.
            if _assert_removable_worktree_path "$WORKTREE_DIR" handle_dry_run; then
                git -C "$SUB_REPO_DIR" worktree remove --force "$WORKTREE_DIR" 2>/dev/null || true
            fi
            # `rmdir` n'est pas gardé, et c'est mesuré plutôt que négligé : il ne
            # retire qu'un répertoire VIDE, donc il ne peut emporter aucun
            # contenu — la classe de l'incident du 28/07 lui est inatteignable.
            PARENT_DIR=$("$PLATFORM_DIR/scripts/derive-worktree-path" --branch "$BRANCH" --no-repo) || PARENT_DIR=""
            [ -n "$PARENT_DIR" ] && rmdir "$PARENT_DIR" 2>/dev/null || true
        else
            jq -n --arg prompt "$PROMPT" \
                '{dry_run:true, repo:null, issue:null, branch:null, worktree_dir:null, prompt:$prompt}'
        fi
        exit 0
    fi
}

_run_claude_pilot() {
    local ENTRY_COMMAND="$1"

    # Unit 3 (mika#1282): flag for dirty-worktree rescue, checked by Unit 2.
    RESCUED_DIRTY_WORKTREE=0
    # mika#2631: flag for the mika#1383 Phase A trailing-content rescue, read by
    # `_rescue_committed_in_the_pilots_place`. Reset per dispatch, like its
    # sibling above, so a stamp from an earlier dispatch cannot leak.
    RESCUED_TRAILING_CONTENT=0
    # mika#2151: SHAs of rescue commits produced during THIS dispatch, and the
    # subset already reported on a PR. Reset here, per dispatch, deliberately:
    # the detector has no backlog — it never scans history, open PRs, or
    # existing branches, so its first fire is necessarily a live event. The
    # reset is also what makes a LATER dispatch's second rescue speak again.
    RESCUE_COMMITS=""
    RESCUE_COMMITS_SIGNALLED=""
    POST_RUN_HEAD=""
    # mika#1772: set when a guardrail killed the session, read by the caller.
    PILOT_SESSION_TERMINATED=0

    STDERR_FILE=$(mktemp)
    STDOUT_FILE=$(mktemp)
    # Persistent stderr copy for post-mortem forensics (mika#1097 Step 0-A).
    # The mktemp file above is deleted after callback delivery; this copy persists
    # alongside the claude-pilot log file so operators can inspect it independently.
    _pilot_log_dir; PERSISTENT_STDERR="$_PILOT_LOG_DIR/${LOG_ID}.stderr"
    # Event-stream capture is `--verbose`, passed unconditionally on the run
    # below — there is no trace flag to add, and adding one would abort the
    # launch (mika#2043).
    #
    # This spot used to build a `--trace` flag from CLAUDE_PILOT_TRACE, citing
    # mika#1097 Step 0-B. Only Step 0-B's dispatch-lib half ever shipped:
    # claude-pilot has never accepted `--trace` (no such argument in
    # `_build_parser`, and `git log -S` finds no commit that ever added one).
    # Measured against the installed CLI with this exact argv, an unknown flag
    # is NOT swallowed — argparse exits 2 with `unrecognized arguments` before
    # the session starts, so arming the old env var would have killed every
    # dispatch of the skill that set it.
    #
    # What `--verbose` gives you, for the zero-artifact diagnosis Step 0-B was
    # written for: every text content block (`log_text`), the init event's
    # session_id and model (`log_init`), a marker for turns that produced
    # nothing observable (`log_turn_summary`, cpp#10), any unhandled SDK message
    # type (`log_unhandled_message`, cpp#123), and the raw stream — StreamEvent
    # plus tool-result UserMessage (`log_verbose`, cpp#125). Raw `thinking`
    # blocks are the one thing it does not surface; that needs a ticket on
    # claude-pilot, not a flag here.
    # mika#1705: pilot-transcript capture. When MIKA_LOG_PILOT_TRANSCRIPTS is on,
    # the mika-spirit executor injects ANTHROPIC_LOG_FILE into this handler's env
    # (AFTER its MIKA_* scrub, since this handler cannot read MIKA_* itself), and
    # points it at ~/.mika/data/pilot-transcripts/<task-id>.jsonl. claude-pilot
    # inherits our env, so ANTHROPIC_LOG_FILE flows through to the subprocess,
    # where claude-pilot-py appends one JSONL line per LLM call. The mika engine
    # tick then ingests finished files into the pilot_transcripts table. Nothing
    # to do here except NOT clobber the inherited env before the run below.
    set +e
    # mika#1996: from here on there is a pilot cycle to judge. Sole writer —
    # the non-empty-output gate reads this to tell "the cycle produced nothing"
    # apart from "no cycle ran", and a second writer would blur the two.
    PILOT_RAN=1
    # CWD_ARGS is intentionally word-split (multiple flags)
    # shellcheck disable=SC2086
    # mika#2165: --log-dir is VALUED, not bare. Bare, it fell through to
    # claude-pilot's own Python `const`, which no override here could move and
    # which the bind could therefore never be guaranteed to cover.
    # mika#2496: `--max-turns` is resolved on THIS line (co-location, as for
    # `--log-dir`) and expands to nothing when the budget is disarmed.
    _pilot_log_dir; _pilot_max_turns "${LABELS:-}"; _run_pilot_sandboxed claude-pilot --verbose --log-dir "$_PILOT_LOG_DIR" --task-id "$LOG_ID" ${_PILOT_MAX_TURNS:+--max-turns $_PILOT_MAX_TURNS} --command "$ENTRY_COMMAND" $CWD_ARGS -- "$PROMPT" >"$STDOUT_FILE" 2>"$STDERR_FILE"
    PILOT_EXIT=$?
    # Persist stderr to durable file before any processing (mika#1097).
    # Scrub secrets from the persistent copy to prevent durable secret retention (mika#903).
    if [ -s "$STDERR_FILE" ]; then
        mkdir -p "$(dirname "$PERSISTENT_STDERR")" 2>/dev/null || true
        _scrub_secrets_from_output < "$STDERR_FILE" > "$PERSISTENT_STDERR" 2>/dev/null || echo "Warning: failed to persist stderr to $PERSISTENT_STDERR" >&2
    fi
    # mika#2165 (AC3): a missing session log can no longer be silent.
    #
    # The internal half already exists and does NOT fire here: claude-pilot's
    # logger.py:34-35 reports an OSError on stderr, but the sandbox root is a
    # writable tmpfs, so mkdir/open/write all SUCCEED and the file is simply
    # lost at teardown. Nothing raises. The only party that can notice is the
    # host, after the fact, by looking for the file it was promised.
    #
    # This must run AFTER the persistence above, which truncates ('>'); written
    # before, the confession would be the thing overwritten.
    #
    # -s, not -f: a .log created and left empty is the same observable failure
    # as a .log never created.
    _pilot_log_dir; _SESSION_LOG_PATH="$_PILOT_LOG_DIR/${LOG_ID}.log"
    if [ ! -s "$_SESSION_LOG_PATH" ]; then
        mkdir -p "$(dirname "$PERSISTENT_STDERR")" 2>/dev/null || true
        echo "dispatch-lib: pilot_log_guard.missing $_SESSION_LOG_PATH is absent or empty after the session — the session-log bind may have dropped (mika#2165)" \
            | tee -a "$PERSISTENT_STDERR" >&2
    fi
    # Issue #135: extract first JSON-object line from stdout
    PILOT_OUTPUT_RAW=$(cat "$STDOUT_FILE" 2>/dev/null)
    PILOT_OUTPUT=$(printf '%s\n' "$PILOT_OUTPUT_RAW" | grep -m1 '^{' || true)
    : "${PILOT_OUTPUT:=$PILOT_OUTPUT_RAW}"
    rm -f "$STDOUT_FILE"

    # Build result message from structured stdout
    STATUS=$(printf '%s\n' "$PILOT_OUTPUT" | jq -r '.status // empty' 2>/dev/null)
    SESSION_ID=$(printf '%s\n' "$PILOT_OUTPUT" | jq -r '.session_id // empty' 2>/dev/null)
    TURNS=$(printf '%s\n' "$PILOT_OUTPUT" | jq -r '.turns // empty' 2>/dev/null)
    # mika#1772: `status: terminated` covers TWO populations, and they need
    # different handling. claude-pilot sets it both for a guardrail abort and
    # for an SDK limit. The first kills a session that has usually done
    # nothing; the second kills one that has often done a great deal. Reading
    # the subtype is how this file tells them apart instead of guessing.
    #
    # mika#2149: the subtype vocabulary is NOT enumerated here. It is owned
    # upstream by `GuardrailAbortReason.guardrail`
    # (claude-pilot/src/claude_pilot/types.py) plus `SDK_TERMINATION_SUBTYPES`
    # and the cpp#187 transport halt in agent.py; downstream it is the `case`
    # table in `_halt_family` below, whose `*)` arm says out loud when a value
    # it does not know arrives. A prose list here went stale by five values in
    # eighteen days (cpp#119, #145, #168, #185, #187) because nothing read it.
    SUBTYPE=$(printf '%s\n' "$PILOT_OUTPUT" | jq -r '.subtype // empty' 2>/dev/null)
    TERMINATION_REASON=$(printf '%s\n' "$PILOT_OUTPUT" | jq -r '.termination_reason // empty' 2>/dev/null)
    # mika#2539: `_resolve_halt_subtype`'s memo is reset HERE, at the site that
    # reads a new session's subtype, rather than at either of its two callers.
    # The memo exists so the rescue commit and the callback banner cannot say
    # different words about the same halt; resetting it next to `SUBTYPE` makes
    # "one session, one answer" a property of the construction instead of
    # something the next editor has to remember.
    unset _HALT_SUBTYPE_RESOLVED _HALT_GUARDRAIL_LINE
    # cpp#54 promised this field to "mika-dev dispatch-lib" as its consumer and
    # nothing here ever read it (mika#2149 P4). It is a qualifier on the
    # `Halt:` line, never a second classification axis: cpp#119 sets it only on
    # a `rate_limited` abort, and it is absent (`exclude_none`) otherwise.
    API_ERROR_STATUS=$(printf '%s\n' "$PILOT_OUTPUT" | jq -r '.api_error_status // empty' 2>/dev/null)
    COST=$(printf '%s\n' "$PILOT_OUTPUT" | jq -r '.cost_usd // empty' 2>/dev/null)
    DURATION=$(printf '%s\n' "$PILOT_OUTPUT" | jq -r '.duration_ms // empty' 2>/dev/null)

    # Compute POST_RUN_HEAD unconditionally (mika#1615): needed by recovery
    # blocks and downstream Unit 2 draft-PR creation regardless of whether
    # claude-pilot produced structured JSON output. Previously computed inside
    # Branch A only — Branch B (exit 0, non-JSON) and Branch C (non-zero exit)
    # silently skipped recovery because POST_RUN_HEAD was never set.
    if [ -n "$PRE_RUN_HEAD" ] && [ -n "$WORKTREE_DIR" ]; then
        POST_RUN_HEAD=$(git -C "$WORKTREE_DIR" rev-parse HEAD 2>/dev/null || true)
    fi

    if [ -n "$STATUS" ]; then
        RESULT="claude-pilot completed (status: ${STATUS}).
Session: ${SESSION_ID:-unknown}
Turns: ${TURNS:-unknown}
Cost: \$${COST:-unknown}
Duration: ${DURATION:-unknown}ms"

        if [ "$PILOT_EXIT" -ne 0 ]; then
            RESULT="${RESULT}
Note: process exited with code ${PILOT_EXIT} after session completed — result is valid."
        fi
    elif [ "$PILOT_EXIT" -eq 0 ]; then
        RESULT="claude-pilot completed (exit 0) but output was not structured JSON.

Stdout:
${PILOT_OUTPUT_RAW}"
    elif [ "$PILOT_EXIT" -eq 78 ]; then
        # mika#2141: 78 is _run_pilot_sandboxed refusing to launch. No pilot
        # process ever existed, so "FAILED (exit code 78)" with an empty stdout
        # would send the operator hunting for pilot drift that cannot be there.
        # The reason lives in $_PILOT_SANDBOX_REFUSAL and on stderr; carry it.
        #
        # mika#2049: the block no longer ends on "Fix the worktree, then
        # re-dispatch." That sentence was written for the two gitdir causes and
        # is FALSE for an egress refusal, whose worktree is healthy and whose
        # broken organ is the relay — a contradiction inside the only text AC2
        # makes readable, pointing the operator at the wrong organ at exactly the
        # moment they read fast. The remedy now travels inside the motive (see
        # the two `_PILOT_SANDBOX_REFUSAL` sites), so the text is entirely
        # motive-borne and the next containment refusal needs no edit here.
        #
        # The sentence that REMAINS is the one true of every cause: this is a
        # refusal, not drift and not a pipeline failure.
        _pilot_log_dir; RESULT="Log path: $_PILOT_LOG_DIR/${LOG_ID}.log

CONTAINMENT REFUSAL (exit 78) — the pilot was never launched.

${_PILOT_SANDBOX_REFUSAL:-The sandbox could not be built safely; see the stderr log.}

This is not pilot drift and not a pipeline failure: dispatch-lib declined to
build the sandbox rather than launch something it could not contain
(mika#2141, mika#2049)."
    else
        _pilot_log_dir; RESULT="Log path: $_PILOT_LOG_DIR/${LOG_ID}.log

claude-pilot FAILED (exit code ${PILOT_EXIT}).

Stdout:
${PILOT_OUTPUT_RAW}"
    fi

    # mika#1772: a session a guardrail killed never ran, so every downstream
    # check would be judging an empty worktree and reporting what it invented.
    # This guard has to live here rather than in dispatch_claude_pilot, because
    # _post_flight_recovery is called from THIS function — by the time control
    # returns to the caller, the false content diagnoses are already in RESULT
    # and a guard there could only prefix text that is already wrong.
    #
    # Post-flight recovery (mika#1615): otherwise runs unconditionally after exit
    # classification. Previously this logic lived inside the if [ -n "$STATUS" ]
    # branch only — Branch B (exit 0, non-JSON) and Branch C (non-zero exit)
    # silently skipped all recovery, losing uncommitted work.
    local _terminated_empty=0 _terminated_with_work=0
    if [ "$STATUS" = "terminated" ]; then
        if _pilot_left_no_work; then _terminated_empty=1; else _terminated_with_work=1; fi
    fi

    if [ "$_terminated_empty" = "1" ]; then
        PILOT_SESSION_TERMINATED=1
        # mika#2029 : résoudre le sous-type ICI, en commande, AVANT la
        # substitution ci-dessous. `RESULT=$(_classify_terminated_session)` est un
        # SOUS-SHELL : le mémo et le `_HALT_SUBTYPE_RESOLVED` qu'il publie
        # mourraient avec lui — le piège que le commentaire de
        # `_resolve_halt_subtype` nomme explicitement. Résolu ici, le mémo est
        # HÉRITÉ par le sous-shell : la bannière `Halt class:` et le motif
        # `NO_PR:` décrivent donc la même résolution par construction, et stderr
        # n'est lu qu'une fois.
        _resolve_halt_subtype
        RESULT=$(_classify_terminated_session)
        # mika#2029 (D1, D5, D6) — ce chemin est le SEUL qui saute
        # `_post_flight_recovery`, donc le seul où aucun des deux sites de pose
        # ne tourne. Le callback partait sans ligne `PR:` ni `NO_PR:` — 8/8 des
        # kills depuis le 2026-09-04 — et le reaper (`engine.rs`
        # `reap_orphaned_parent_tasks`) écrivait son défaut
        # `callback_delivered_without_pr_url`, motif qui confond ce kill avec un
        # callback malformé. La justification est STRUCTURELLE, pas statistique :
        # le contrat total de mika#2121 veut exactement une ligne par callback
        # livré, donc ce chemin en doit une même si la classe s'éteignait demain.
        # Posé après l'affectation de RESULT ci-dessus, qui écrase et n'ajoute pas.
        _set_pr_status_line "NO_PR: $(_no_pr_reason_from_halt_subtype "${_HALT_SUBTYPE_RESOLVED:-}")"
    else
        _post_flight_recovery
        if [ "$_terminated_with_work" = "1" ]; then
            # A session killed AFTER producing work still needs every recovery
            # step above — the mika#1282 dirty-worktree rescue most of all, since
            # the next dispatch force-removes this worktree. It only needs the
            # operator to know the session did not finish, so the banner leads
            # and the measured recovery output follows.
            RESULT="$(_classify_terminated_session banner)

${RESULT}"
        fi
    fi

    # mika#2729 — le détecteur de régression d'invocation de la fin de pipeline
    # allégée par mika#2694. Trois propriétés de CE point précis :
    #
    #   * il est sur TOUTES les branches de sortie (JSON structuré, exit 0 non
    #     structuré, exit non nul, refus de containment) — le motif mika#1615,
    #     dont l'absence avait fait sauter toute la récupération post-vol sur les
    #     branches B et C ;
    #   * `RESULT` y est déjà composé, donc le paragraphe de régression s'ajoute
    #     à un texte existant au lieu de l'écraser ;
    #   * la ligne est AVANT les 10 Ko de logs et le `head -c 92000` ci-dessous,
    #     qui coupe la FIN : elle survit donc à la troncature du callback.
    _detect_lean_tail_regression

    # Append stderr tail for debugging context (last 10KB)
    if [ -s "$STDERR_FILE" ]; then
        STDERR_TAIL=$(tail -c 10000 "$STDERR_FILE" | _scrub_secrets_from_output)
        RESULT="${RESULT}

Logs (last 10KB):
${STDERR_TAIL}"
    fi
    rm -f "$STDERR_FILE"

    # Truncate to ~90KB to stay within the 100KB callback limit
    RESULT=$(printf '%s' "$RESULT" | head -c 92000)
}

# Did the finished pilot session leave anything behind?
#
# mika#1772. This is the measurement that separates the two populations
# `status: terminated` covers. A guardrail kill at turn 1 leaves no commit and a
# clean tree; an SDK-limit kill at turn 40 can leave both. Only the first may
# skip the recovery chain, and only the first may be told "nothing was written".
#
# Returns 0 (no work) when HEAD did not move AND the worktree is clean. A worktree
# that cannot be inspected counts as no work — the caller then reports a session
# failure rather than inventing a content diagnosis, which is the conservative
# direction for a tree nobody can read.
_pilot_left_no_work() {
    [ -n "$WORKTREE_DIR" ] && [ -d "$WORKTREE_DIR" ] || return 0
    [ "${PRE_RUN_HEAD:-}" = "${POST_RUN_HEAD:-}" ] || return 1
    [ -z "$(git -C "$WORKTREE_DIR" status --porcelain 2>/dev/null)" ] || return 1
    return 0
}

# LA SIGNATURE D'INVOCATION DE LA FIN DE PIPELINE RETIRÉE (mika#2729).
#
# UN SEUL SITE DE VÉRITÉ. mika#2694 a retiré `ce-simplify-code` et
# `ce-code-review` de la fin de pipeline des pilotes, et son essai borné (#2728)
# a mesuré que le crochet tient : 0 invocation sur 45 transcripts post-consigne,
# contrôle positif à 1 sur chacun des trois témoins pré-consigne. Ce que l'essai
# ne fournit pas, c'est un moyen de s'en apercevoir le jour où ça repart — une
# mise à jour du plugin, un `CLAUDE.md` tronqué par le cap de `claude_md_size`,
# un vol dispatché autrement. Le mode de panne coûte un vol entier : trois vols
# mesurés morts à 201/200 dans cette queue (#2683, #2654, mika#2693), aucun
# n'ayant ouvert sa PR lui-même.
#
# Forme établie par `grep -oh` sur les trois témoins AVANT tout comptage
# (§ III de docs/solutions/dev-loop/un-essai-dabsence-exige-un-controle-positif-sur-son-instrument.md) :
#
#     "name": "Skill", "input": {"skill": "compound-engineering:ce-simplify-code"
#
# Le motif en dérive avec UN SEUL degré de liberté ajouté, et les deux propriétés
# que l'essai a mesurées sont traitées différemment — c'est délibéré :
#
#   * L'ANCRAGE EST EXIGÉ. Les trois clés doivent être adjacentes dans cet ordre.
#     La sous-chaîne nue `compound-engineering:ce-simplify-code` apparaît dans le
#     corps de mika#2694, dans le document de #2728, dans `CLAUDE.md` et dans le
#     plan de ce ticket : un détecteur non ancré crie sur tout document qui PARLE
#     du ticket. Mesuré — la session d'observation était dans la population
#     observée.
#   * L'ESPACEMENT EST NEUTRALISÉ. Au grooming de mika#2694,
#     `grep '"skill":"compound-engineering:ce-simplify-code"'` (sans espaces) a
#     rendu ZÉRO fichier sur 44 — un faux négatif complet qui se lisait exactement
#     comme le résultat espéré. Épingler la forme espacée reconduirait le piège à
#     l'identique le jour où le sérialiseur amont change : `jq -c` et
#     `json.dumps(separators=(",", ":"))` produisent tous deux la forme compacte.
#     Le motif accepte les deux, et un contrôle négatif de la suite l'épingle.
#
# Le piège 6 de #2728 (accents échappés en `\uXXXX`) est sans objet : la
# signature est intégralement ASCII.
#
# L'accolade est écrite `[{]` et non `\{` : zéro antislash dans le motif, donc
# les probes de mutation de la suite le réécrivent par un `sed` lisible au lieu
# d'un échafaudage d'échappements — et un motif qu'on n'arrive pas à muter est un
# motif dont on ne sait pas s'il est porteur.
_LEAN_TAIL_SIG='"name"[[:space:]]*:[[:space:]]*"Skill"[[:space:]]*,[[:space:]]*"input"[[:space:]]*:[[:space:]]*[{][[:space:]]*"skill"[[:space:]]*:[[:space:]]*"compound-engineering:'

# Compte les OCCURRENCES de la signature pour un skill, jamais les lignes.
#
# Une ligne de transcript porte toute une réponse LLM, donc deux invocations dans
# le même tour tiennent sur une seule ligne et `grep -c` en compterait une. D'où
# `-o` puis `wc -l`. Un seul site porte ce pipeline, pour que les deux moitiés du
# motif ne puissent pas dériver.
#
# L'ANCRAGE EST COMPOSÉ ICI, ET IL A DEUX MORCEAUX : le préfixe des trois clés
# (`$_LEAN_TAIL_SIG`) et le guillemet FERMANT ajouté derrière le nom du skill.
# Mesuré en construisant la probe X1 de la suite : réduire le seul préfixe à la
# sous-chaîne nue ne suffit pas à faire crier le détecteur sur une mention en
# prose — le `"` final la refuse encore. Les deux morceaux sont donc porteurs, et
# X1 mute CE site plutôt que la seule constante.
#
# $1 nom du skill  $2 chemin du transcript
_lean_tail_count() {
    grep -Eoh "${_LEAN_TAIL_SIG}$1\"" "$2" 2>/dev/null | wc -l | tr -d '[:space:]'
}

# Le détecteur de régression d'invocation (mika#2729).
#
# POURQUOI ICI, et pas en CI. Un `scripts/check-*.sh` n'a aucun transcript à lire
# sur un runner : il porterait sur la CONSIGNE dans `CLAUDE.md`. Or un `CLAUDE.md`
# intact et un plugin qui regonfle la fin de pipeline est précisément la
# conjonction que ce ticket craint — ce lint-là serait vert ce jour-là. Un test
# Rust sur un transcript-fixture ne mesure aucun vol réel : il mesure la fixture.
# Une garde côté `qa-review` n'a pas le transcript sous la main — elle tourne sur
# un webhook PR, dans un autre process, à un moment où le fichier est déjà ingéré
# et supprimé. Cet emplacement est le seul qui observe le COMPORTEMENT.
#
# LE TRANSCRIPT EST GARANTI PRÉSENT ET COMPLET À CET INSTANT. Le JSONL n'est
# ingéré puis supprimé par le moteur qu'une fois sa tâche sortie de
# `pending`/`in_progress`, ce qui suit le trap EXIT de ce fichier (contrat écrit à
# `crates/mika-agent/src/task_engine/engine.rs`, « Race safety (mika#1705
# Risk 5) »). Et `claude-pilot` a rendu : `PILOT_EXIT` est déjà capturé, donc le
# fichier n'est plus en cours d'écriture.
#
# LE CHEMIN EST DÉCLARÉ PAR SON PRODUCTEUR, JAMAIS RE-DÉRIVÉ. L'exécuteur injecte
# `ANTHROPIC_LOG_FILE` dans l'env du handler, et la variable est dans
# `_PILOT_SANDBOX_ENV_ALLOWLIST` : elle est lisible depuis ici, qui tourne hors du
# bac à sable. On la lit TELLE QUELLE, sans dériver
# `$HOME/.mika/data/pilot-transcripts/${LOG_ID}.jsonl` en rechange — un chemin
# re-dérivé est la façon canonique de fabriquer un faux négatif muet.
#
# TROIS ÉTATS, JAMAIS UN SILENCE. `absent` n'est pas `0` (mika#2331). Sans
# `lean_tail_unmeasured`, « le détecteur veille et ne trouve rien » et « le
# détecteur ne regarde rien » seraient indistinguables — classe mika#2205,
# appliquée à l'organe même que ce ticket livre.
#
# LE SINK N'EST PAS NÉGOCIABLE, ET CE N'EST PAS `>&2` SEUL. Le commentaire de
# `_emit_pilot_budget_line` l'a déjà payé : cette garde tourne APRÈS le
# lancement, donc hors de la redirection `2>"$STDERR_FILE"` du site de lancement,
# et l'exécuteur ne lit le stderr propre de dispatch-lib que sur
# `!status.success()`. Un dispatch implement RÉUSSIT : la ligne serait jetée sans
# être lue. D'où `tee -a "$PERSISTENT_STDERR"`, comme `pilot_log_guard.missing`.
# `lean_tail_regression` va EN PLUS dans `RESULT`, qui remonte dans le callback
# donc chez mika-dev et chez l'opérateur ; `lean_tail_clean` n'y va PAS — une
# ligne nominale sur chaque dispatch est du bruit dans le canal d'alerte, et le
# stderr durable suffit à répondre à « l'instrument a-t-il regardé ce vol ? ».
#
# AUCUN PRÉDICAT SUR `SKILL`. La mesure est la même pour `dev-pilot` et
# `dev-groom`, une invocation est anormale dans les deux cas, et l'exécuteur
# n'injecte déjà `ANTHROPIC_LOG_FILE` que pour ces deux skills : le filtre existe
# en amont, le redoubler ici serait un second site à garder en phase.
#
# AUCUN NOUVEAU COMMUTATEUR. La garde ne refuse rien, elle mesure et nomme.
# `MIKA_LOG_PILOT_TRANSCRIPTS` gouverne déjà la disponibilité du transcript, et
# son état « off » a son token.
_detect_lean_tail_regression() {
    local _transcript="${ANTHROPIC_LOG_FILE:-}"
    local _sink="${PERSISTENT_STDERR:-/dev/null}"
    mkdir -p "$(dirname "$_sink")" 2>/dev/null || true

    if [ -z "$_transcript" ] || [ ! -r "$_transcript" ]; then
        echo "dispatch-lib: lean_tail_unmeasured transcript=absent — ANTHROPIC_LOG_FILE non déclarée ou illisible ; l'absence d'invocation n'est PAS mesurée (mika#2729)" \
            | tee -a "$_sink" >&2
        return 0
    fi

    local _simplify _code_review
    _simplify=$(_lean_tail_count "ce-simplify-code" "$_transcript")
    _code_review=$(_lean_tail_count "ce-code-review" "$_transcript")

    if [ "${_simplify:-0}" -gt 0 ] || [ "${_code_review:-0}" -gt 0 ]; then
        echo "dispatch-lib: lean_tail_regression transcript=${_transcript} simplify=${_simplify} code_review=${_code_review} — un vol de pilote a réinvoqué la fin de pipeline retirée par mika#2694 (mika#2729)" \
            | tee -a "$_sink" >&2
        RESULT="${RESULT}

LEAN TAIL REGRESSION (mika#2729) — ce vol a réinvoqué la fin de pipeline que
mika#2694 avait retirée : ce-simplify-code x${_simplify}, ce-code-review
x${_code_review}. Le plafond de tours ne les tient pas — trois vols mesurés morts
à 201/200 dans cette queue (#2683, #2654, mika#2693), aucun n'ayant ouvert sa PR
lui-même. Le crochet qui les retirait a lâché : plugin mis à jour, \`CLAUDE.md\`
tronqué par le cap de \`claude_md_size\`, ou vol dispatché autrement.
Transcript : ${_transcript}"
    else
        echo "dispatch-lib: lean_tail_clean transcript=${_transcript} simplify=0 code_review=0 (mika#2729)" \
            | tee -a "$_sink" >&2
    fi
}

# Did this cycle produce anything at all? (mika#1996)
#
# The measurement `_pilot_left_no_work` performs is the right one, but it is
# reachable from a single branch — `STATUS = terminated`. Every other exit path
# (status: success with zero tool_use, exit 0 with unstructured output, non-zero
# exit, handler crash) delivers a verdict without anyone having looked at what
# the cycle produced. Measured on 2026-08-29: of the 120 most recent pilot
# sessions, 102 made ZERO tool calls and none exceeded 2; the last session above
# 10 tool calls was 2026-07-29. Every one of them reported success.
#
# NON-EMPTY is defined as: the cycle left at least one trace of production
# observable OUTSIDE its own process. Four proofs, first hit wins:
#
#   P1  a PR belongs to it                      (PR_URL)
#   P2  the branch advanced WITH content        (PRE..POST, non-empty diff)
#   P3  the worktree carries written files      (git status --porcelain)
#   P4  a MOTIVATED terminal disposition        (conclusive Outcome: AND >=1 tool call)
#
# What this explicitly does NOT count, because each one is what the loop used to
# accept instead of looking:
#   - process signals: exit code 0, `status: success`, callback delivered, a
#     task_id coming back;
#   - the model's output volume: turns, text length, cost, duration;
#   - files outside the repository (logs, /tmp, trace artifacts) — writing to
#     your own log is not producing;
#   - commits with no content: an --allow-empty marker (the wip(mika#1383)
#     rescue marker is one by construction) moves HEAD without producing
#     anything, so P2 requires a non-empty diff, not a moved HEAD;
#   - a disposition on its own: P4 is a conjunction, never an alternative. An
#     `Outcome:` line with zero tool calls is text about work, not work.
#   - reading: a session that made 40 read-only tool calls and left no P1-P3 and
#     no conclusive disposition is empty.
#
# Note the asymmetry, which is deliberate: the tool-call count is NOT the
# non-emptiness criterion. It qualifies P4 and enriches the message. It can
# neither rescue a cycle that produced nothing nor condemn one that produced
# something — it is read from a file that can be missing, and a criterion that
# depends on a missing file manufactures false reds.
#
# Three verdicts, not two. `undetermined` exists because a detector forced to
# choose between green and red when it has no ground to measure will always
# choose wrong: fail-closed manufactures false reds (and a false red trains
# people to ignore red), fail-open reproduces the original silence.
#
# Pure measurement: this function NEVER touches RESULT. Sets
# CYCLE_OUTPUT_VERDICT (produced|empty|undetermined), CYCLE_OUTPUT_EVIDENCE
# (what was measured, never what was assumed) and CYCLE_TOOL_CALLS.
_measure_cycle_output() {
    CYCLE_OUTPUT_VERDICT=""
    CYCLE_OUTPUT_EVIDENCE=""
    CYCLE_TOOL_CALLS=""

    local _wt_readable=0
    if [ -n "${WORKTREE_DIR:-}" ] && [ -d "${WORKTREE_DIR:-}" ] \
       && git -C "$WORKTREE_DIR" rev-parse --git-dir >/dev/null 2>&1; then
        _wt_readable=1
    fi

    # Tool-call count. `[tool:request]` is the first statement of claude-pilot's
    # canUseTool handler (claude-pilot/src/claude_pilot/permissions.py), so zero
    # means the SDK never invoked the callback — the model emitted no tool_use
    # at all. KTD3 of mika#1772 applies: stderr only enriches. An absent or
    # unreadable copy leaves the count empty and never decides a verdict.
    local _stderr_path
    _pilot_log_dir; _stderr_path="$_PILOT_LOG_DIR/${LOG_ID:-}.stderr"
    if [ -n "${LOG_ID:-}" ] && [ -r "$_stderr_path" ]; then
        CYCLE_TOOL_CALLS=$(grep -c '\[tool:request\]' "$_stderr_path" 2>/dev/null || true)
        case "${CYCLE_TOOL_CALLS}" in
            ''|*[!0-9]*) CYCLE_TOOL_CALLS="" ;;
        esac
    fi

    # --- P1: a PR belongs to this cycle. Measurable without a worktree.
    # The RESULT fallback matters on the crash path: the EXIT trap discovers the
    # PR with `gh pr list` and writes it as a `PR:` line without ever setting
    # PR_URL, so reading the variable alone would call a cycle with an open PR
    # empty.
    local _pr_line
    _pr_line=$(grep -m1 -E '^PR: http' <<<"${RESULT:-}" || true)
    if [ -n "${PR_URL:-}" ] || [ -n "$_pr_line" ]; then
        CYCLE_OUTPUT_VERDICT="produced"
        CYCLE_OUTPUT_EVIDENCE="PR ${PR_URL:-${_pr_line#PR: }}"
        return 0
    fi

    if [ "$_wt_readable" = "1" ]; then
        # --- P2: the branch advanced AND the advance carries content.
        # Both endpoints are verified to exist first: a stale SHA (worktree
        # recreated between runs) would make `git diff` exit 128, which reads
        # identically to "there is a diff" and would fabricate a produced verdict.
        if [ -n "${PRE_RUN_HEAD:-}" ] && [ -n "${POST_RUN_HEAD:-}" ] \
           && [ "${PRE_RUN_HEAD}" != "${POST_RUN_HEAD}" ] \
           && git -C "$WORKTREE_DIR" cat-file -e "${PRE_RUN_HEAD}^{commit}" 2>/dev/null \
           && git -C "$WORKTREE_DIR" cat-file -e "${POST_RUN_HEAD}^{commit}" 2>/dev/null \
           && ! git -C "$WORKTREE_DIR" diff --quiet "$PRE_RUN_HEAD" "$POST_RUN_HEAD" 2>/dev/null; then
            local _commit_count
            _commit_count=$(git -C "$WORKTREE_DIR" rev-list --count "${PRE_RUN_HEAD}..${POST_RUN_HEAD}" 2>/dev/null || true)
            CYCLE_OUTPUT_VERDICT="produced"
            CYCLE_OUTPUT_EVIDENCE="${_commit_count:-?} commit(s) carrying a non-empty diff (${PRE_RUN_HEAD}..${POST_RUN_HEAD})"
            return 0
        fi

        # --- P3: the worktree carries written files.
        if [ -n "$(git -C "$WORKTREE_DIR" status --porcelain 2>/dev/null)" ]; then
            CYCLE_OUTPUT_VERDICT="produced"
            CYCLE_OUTPUT_EVIDENCE="worktree carries uncommitted file changes"
            return 0
        fi
    fi

    # --- P4: a motivated terminal disposition. The conjunction is the point:
    # this is the clause that keeps a legitimately short cycle — a grooming that
    # escalates with a reason, a run that finds the work already done and says
    # so — out of the failure column, WITHOUT letting a silent session buy its
    # way out with a line of text.
    local _disposition
    _disposition=$(grep -m1 -E '^Outcome: (PR_OPENED|PLAN_COMMITTED|PLAN_GROOMED|ESCALATE)' <<<"${RESULT:-}" || true)
    if [ -n "$_disposition" ] && [ -n "$CYCLE_TOOL_CALLS" ] && [ "$CYCLE_TOOL_CALLS" -ge 1 ]; then
        CYCLE_OUTPUT_VERDICT="produced"
        CYCLE_OUTPUT_EVIDENCE="terminal disposition '${_disposition#Outcome: }' after ${CYCLE_TOOL_CALLS} tool call(s)"
        return 0
    fi

    # --- No ground to measure. Not a content verdict.
    if [ "$_wt_readable" != "1" ]; then
        CYCLE_OUTPUT_VERDICT="undetermined"
        CYCLE_OUTPUT_EVIDENCE="no readable git worktree at '${WORKTREE_DIR:-<unset>}'"
        return 0
    fi

    # --- Empty. Say what was measured, never more than was measured.
    local _head_fact
    if [ -z "${PRE_RUN_HEAD:-}" ] || [ -z "${POST_RUN_HEAD:-}" ]; then
        _head_fact="no HEAD range recorded"
    elif [ "${PRE_RUN_HEAD}" = "${POST_RUN_HEAD}" ]; then
        _head_fact="HEAD did not move"
    else
        _head_fact="HEAD moved but the commit range has an empty diff"
    fi
    CYCLE_OUTPUT_VERDICT="empty"
    CYCLE_OUTPUT_EVIDENCE="${_head_fact}, worktree clean, no PR, no motivated terminal disposition; tool calls: ${CYCLE_TOOL_CALLS:-unmeasured}"
    return 0
}

# The gate. A cycle that produced nothing may no longer report success.
#
# mika#1996, born from mika#1910. Bearing Prime 2026-08-26:
# CONTROL-MUST-BE-UNAVOIDABLE — a guarantee exists only if EVERY path producing
# the guarded effect crosses the control point. The guarded effect here is "a
# cycle verdict reaches mika-dev", and it has two producers: _deliver_callback
# and the EXIT trap, which sends its own callback rather than calling it. Both
# call this function; test-dispatch-lib.sh holds a static guard that fails if a
# third delivery site ever appears without it.
#
# Anti-vacuity runs BOTH ways, and the positive direction is the load-bearing
# one: on `produced` this function leaves RESULT byte-for-byte identical. A gate
# that only ever fails would be satisfied by "always fail", which is worth
# exactly as much as the silent success it replaces.
_gate_non_empty_cycle() {
    # No pilot session ran, so there is no cycle to judge. This covers the
    # dispatcher's own deliberate exits — the mika#988 closed-issue auto-skip,
    # the mika#2012 already-groomed refusal, a dry run, a crash before launch.
    # Their callbacks are structured decisions (the auto-skip ones are a JSON
    # document mika-dev and the audit dashboard parse), not prose to annotate,
    # and calling a deliberate decision "empty" would be exactly the false red
    # this gate exists to avoid — a false red trains people to ignore red.
    #
    # mika#2634 — THIS short-circuit is also what covers `Outcome: LAUNCHER_DEAD`,
    # and that is a rectification of the plan rather than an omission. The plan
    # (U2-6) prescribed adding `^Outcome: LAUNCHER_DEAD` to the alternation
    # below, by analogy with what mika#2545 had to pay for `ESCALATE`. Reading
    # the code refuses it: `PILOT_RAN=1` is set inside `_run_claude_pilot`, and
    # the launcher smoke test exits long before — so this guard's own comment
    # ("a crash before launch") already names the population, by a STRONGER
    # term than a RESULT grep. Adding the pattern would be a defence on an
    # unreachable population, i.e. a guard whose silence proves nothing
    # (mika#2205). The verifiable half is the other one: that the launcher-dead
    # RESULT matches NONE of the six retryable patterns below — asserted by
    # test-dispatch-lib.sh, not left to a reading.
    if [ "${PILOT_RAN:-0}" != "1" ]; then
        echo "cycle_output.not_applicable: no pilot session ran — nothing to judge (task=${TASK_ID:-unknown} skill=${SKILL:-unknown})" >&2
        return 0
    fi

    _measure_cycle_output

    echo "cycle_output.${CYCLE_OUTPUT_VERDICT}: ${CYCLE_OUTPUT_EVIDENCE} (task=${TASK_ID:-unknown} skill=${SKILL:-unknown} session=${SESSION_ID:-unknown})" >&2

    case "$CYCLE_OUTPUT_VERDICT" in
        produced)
            # RESULT untouched. This is an invariant, not an optimisation.
            return 0
            ;;
        undetermined)
            if ! grep -qF -- 'Measurement: cycle output undetermined' <<<"${RESULT:-}"; then
                RESULT="${RESULT}

Measurement: cycle output undetermined — ${CYCLE_OUTPUT_EVIDENCE}. This is NOT a content verdict: the non-empty-output gate (mika#1996) had no ground to measure. The outcome above is the cycle's own."
            fi
            return 0
            ;;
    esac

    # --- empty ---

    # Idempotent: _deliver_callback and the EXIT trap can both run in one
    # process. One banner, not two.
    if grep -qF -- 'PIPELINE FAILURE: empty_completion' <<<"${RESULT:-}"; then
        return 0
    fi

    # A cycle already classified as failed or cancelled keeps its own diagnosis.
    # Stacking a second one is the surest way to make red unreadable, and the
    # first diagnosis is always the more specific: a terminated session, a push
    # violation (mika#1318), a handler crash, an operator cancel (mika#749) each
    # name a cause this gate could only describe as an absence. `STATUS=CANCELLED*`
    # additionally has to lead the callback for mika-dev's parser, which a
    # prefixed banner would break.
    #
    # mika#2545 — `^Outcome: ESCALATE` joins the alternation, and this is the
    # FRAGILE half of that ticket rather than a courtesy. `PIPELINE FAILURE:` was
    # also what took an escalated groom out of the `empty_completion` population;
    # dropping it from `_escalate_groom` without compensating here would expose a
    # deliberate terminal disposition to a false red — exactly what this gate's
    # own comment says it exists to avoid. P4 already recognises `ESCALATE` as a
    # motivated disposition, but only UNDER `CYCLE_TOOL_CALLS >= 1`; an escalated
    # groom whose stderr copy is absent or unreadable has no measured count and
    # would land here. Both terms are needed; neither is redundant.
    if grep -qE '(PIPELINE FAILURE:|STRUCTURAL VIOLATION:|HANDLER CRASH|^STATUS=CANCELLED|^Outcome: PIPELINE_INCOMPLETE|^Outcome: ESCALATE)' <<<"${RESULT:-}"; then
        echo "cycle_output.empty.banner_skipped: callback already carries a terminal classification — not stacking a second diagnosis" >&2
        return 0
    fi

    RESULT="PIPELINE FAILURE: empty_completion — this cycle produced nothing, and a cycle that produces nothing does not succeed (mika#1996).

Measured: ${CYCLE_OUTPUT_EVIDENCE}
Applied definition: a cycle is non-empty when it left a trace of production observable outside its own process — a PR, commits carrying a non-empty diff, written files in the worktree, or a conclusive disposition backed by at least one tool call. Exit code 0, \`status: success\`, a delivered callback and a returned task_id are NOT production signals; neither are turns, cost or duration.
What this is not: this is a session-level verdict, not a review of content quality. The pilot did not fail at the work — it did not do any.

${RESULT}"

    local _outcome_line="Outcome: PIPELINE_INCOMPLETE — empty_completion: ${CYCLE_OUTPUT_EVIDENCE}"
    if grep -qE '^Outcome: ' <<<"$RESULT"; then
        # First `Outcome:`-anchored line only. awk rather than sed: the evidence
        # string is data and must not be re-read as a replacement pattern.
        RESULT=$(awk -v repl="$_outcome_line" \
            'BEGIN { done = 0 }
             /^Outcome: / && !done { print repl; done = 1; next }
             { print }' <<<"$RESULT")
    else
        RESULT="${RESULT}

${_outcome_line}"
    fi
}

# Compose the callback for a pilot session claude-pilot terminated.
#
# mika#1772. On 2026-08-28 two dev-groom dispatches of mika#2013 came back with
# `status: terminated`, `Turns: 2`, and `[guardrail] idle_timeout: No meaningful
# progress for 300s` — the first made zero tool calls, the second made one. No
# plan was written and the architect was never reached. dispatch-lib ran the
# whole content-validation chain over that empty session anyway and produced a
# callback whose first three statements were all false, the loudest of them
# telling the operator to go find a missing architect verdict.
#
# Two modes, because `terminated` covers two populations (see _pilot_left_no_work):
#   full   — the session left nothing. The message says so, and carries the
#            Outcome line, because the caller skipped the recovery chain.
#   banner — the session left work. Says only what was measured and carries NO
#            Outcome line; the recovery chain ran and owns that.
#
# Reads STATUS, SUBTYPE, TERMINATION_REASON, SESSION_ID, TURNS, DURATION,
# PRE_RUN_HEAD, POST_RUN_HEAD, LOG_ID, STDERR_FILE. Prints the callback body.
# mika#2149 (C-1): one halt motif -> `<family>|<hint>|<meaning>` on stdout.
#
# This `case` IS the downstream enumeration of claude-pilot's halt vocabulary —
# the upstream one is `GuardrailAbortReason.guardrail` in
# claude-pilot/src/claude_pilot/types.py, plus `SDK_TERMINATION_SUBTYPES` and
# the cpp#187 transport halt in agent.py. test-dispatch-lib.sh's drift guard
# reads that Literal and refuses any value this table would class `unknown`.
#
# The three hints are annotations, not decisions — nothing reads them to
# decide a retry yet (out of scope, see the ticket):
#   transient     — the cause is OUTSIDE the session (quota, model mute
#                   upstream); a re-run has a fair chance of not seeing it again.
#   deterministic — the cause is IN what the session did; a re-run from the
#                   same state reproduces it, and what matters is what it left.
#   investigate   — a re-run teaches nothing until the cause has been read.
#                   Neither a promise nor a ban: a pointer to the log.
# Each hint is written to the height of what the upstream comment asserts
# (source cited per row) and no further; where upstream does not rule —
# stall_detected, empty_response, idle_timeout — the hint is `investigate`.
#
# The `*)` arm is the whole point (R-4): a subtype added upstream is classed
# `unknown`, hinted `investigate`, and the CALLER (`_classify_terminated_session`)
# writes the `halt_family.unknown` line into the two sinks that actually
# persist. Not from here, and not with a bare `>&2`: this function runs inside
# `dispatch_claude_pilot`, whose fd 2 is `/dev/null` from the moment
# `exec 9>>"$TRACE_FILE" 2>/dev/null` runs (mika#903), and outside the one
# `2>"$STDERR_FILE"` redirection that covers the pilot command alone — the
# Signal M class the root CLAUDE.md documents, found by the mika#2149 review.
_halt_family() {
    local subtype="${1:-}"
    case "$subtype" in
        rate_limited)
            printf '%s\n' "quota_throttled|transient|the API refused (429) and the SDK exhausted its backoff; the session did nothing wrong" ;;                       # cpp#119, cpp#133
        awaiting_model)
            printf '%s\n' "model_never_resumed|transient|the model never returned the first token of the next turn; the session was waiting, not looping" ;;             # cpp#145
        awaiting_tool)
            printf '%s\n' "tool_never_returned|investigate|a tool never returned its result; re-running without reading which one replays it" ;;                       # cpp#145
        idle_timeout)
            printf '%s\n' "session_silent|investigate|real silence with nobody outstanding; the cause is in the log, not in a re-run" ;;                                # cpp#54, refined cpp#145
        stream_stalled)
            printf '%s\n' "model_stalled|transient|the model stopped mid-generation (turn open, pings only) with nobody outstanding; a re-run has a fair chance" ;;      # cpp#219, cpp#222
        stall_detected)
            printf '%s\n' "model_unproductive|investigate|N turns without a tool call; the starting state leads the model nowhere" ;;                                   # cpp#54
        empty_response)
            printf '%s\n' "model_unproductive|investigate|N consecutive empty responses" ;;                                                                              # cpp#54
        watchdog_error)
            printf '%s\n' "pilot_bug|investigate|the watchdog itself raised; a claude-pilot defect, not a session one" ;;                                               # cpp#168
        prompt_cache_dead)
            printf '%s\n' "substrate|investigate|the prompt cache is no longer read; check the relay (mika#2313/#2316) before any re-run" ;;                              # cpp#185 D1
        error_max_turns)
            printf '%s\n' "budget_exhausted|deterministic|SDK turn limit reached; work was produced and the recovery chain carries it" ;;                              # agent.py SDK_TERMINATION_SUBTYPES
        error_max_budget_usd)
            printf '%s\n' "budget_exhausted|deterministic|SDK dollar limit reached; work was produced and the recovery chain carries it" ;;                            # agent.py SDK_TERMINATION_SUBTYPES
        transport_message_too_large)
            printf '%s\n' "transport|investigate|one NDJSON message exceeded max_buffer_size" ;;                                                                         # cpp#187
        *)
            printf '%s\n' "unknown|investigate|subtype outside the downstream table; see _halt_family in dispatch-lib.sh and GuardrailAbortReason in claude-pilot" ;;
    esac
}

# The three hints' one-line definitions, rendered after the family so the
# operator reading the callback does not have to open this file.
_halt_hint_meaning() {
    case "${1:-}" in
        transient)     printf '%s' "the cause is outside the session; a re-run has a fair chance of not seeing it again" ;;
        deterministic) printf '%s' "the cause is in what the session did; a re-run from the same state reproduces it — what it left behind is what counts" ;;
        *)             printf '%s' "a re-run teaches nothing until the cause has been read; neither a promise nor a ban" ;;
    esac
}

# Le motif `NO_PR:` d'un pilote tué par un garde-fou sans avoir produit (mika#2029).
#
# POURQUOI LE SOUS-TYPE ET NON LA FAMILLE (D2). `_halt_family` rend six familles
# pour douze sous-types : `budget_exhausted` confond `error_max_turns` et
# `error_max_budget_usd`, `model_unproductive` confond `stall_detected` et
# `empty_response`. La distribution mesurée sur 578 sessions (30 jours, mika#2029
# M2) sépare justement `error_max_turns` (30) de `stall_detected` (6) et de
# `idle_timeout` (5) — trois remèdes différents. Un motif qui porte la famille
# rendrait ces trois-là indiscernables dans `tasks.result`, c'est-à-dire
# exactement la mesure que ce ticket existe pour rendre possible. Le prix est un
# motif long (`callback_no_pr_pilot_terminated_error_max_turns`, 46 caractères) ;
# la colonne est un TEXT libre, donc c'est un prix et non une limite.
#
# POURQUOI LA NORMALISATION (D3). Le lecteur de cette ligne est `RE_NO_PR` dans
# `dispatcher.rs` : `(?m)^NO_PR:\s+([a-z_]+)`. Un caractère hors `[a-z_]` ne fait
# pas échouer le parse — il le TRONQUE, et le motif tronqué ressemble à une
# mesure. `Error-Max-Turns` arriverait dans `tasks.result` en
# `callback_no_pr_pilot_terminated_error`, un motif plausible, agrégeable, et
# faux. La normalisation rend cette classe impossible plutôt que de compter sur
# ce que le producteur amont écrit : les sous-types viennent d'un `Literal`
# Python (claude-pilot `types.py`) que personne ici ne contrôle.
#
# Une résolution VIDE est une résolution — « cette session n'a laissé aucun
# signal de halte » — et elle a son propre motif. La laisser produire
# `pilot_terminated_` tendrait à `RE_NO_PR` une queue vide : le `+` ne matcherait
# pas, la ligne serait ignorée, et le kill retomberait dans le générique que ce
# livrable comble.
_no_pr_reason_from_halt_subtype() {
    local s="${1:-}"
    [ -n "$s" ] || { printf '%s' "pilot_terminated_unknown"; return 0; }
    s=$(printf '%s' "$s" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z_' '_')
    printf '%s' "pilot_terminated_${s}"
}

# Resolve THE halt subtype of this session, once, for every consumer (mika#2539).
#
# WHY THIS IS A FUNCTION AND NOT A `$SUBTYPE` READ. Two sites now ask what halted
# the session: the callback banner (`_classify_terminated_session`) and the
# rescue commit subject (`_rescue_cause_token`). The answer is NOT `$SUBTYPE`,
# because a `terminated` result does not always carry one — the mika#2149 (C-4)
# fallback scrapes the `[guardrail]` line out of stderr and derives the subtype
# from it. A second site reading `$SUBTYPE` raw would therefore diverge from the
# banner on exactly that population: the banner would say
# `Halt class: session_silent` while the commit said `rescue no_halt_signal`.
# Two contradictory statements about one session, one of them carved into git
# history for good — the mika#2539 defect reproduced by its own fix.
#
# IT PUBLISHES VARIABLES AND WRITES NOTHING TO STDOUT, deliberately. A caller
# doing `x=$(_resolve_halt_subtype)` runs it in a SUBSHELL, so both the memo and
# `_HALT_GUARDRAIL_LINE` would die with that subshell — measured: the first draft
# returned the subtype on stdout, and `_classify_terminated_session` rendered
# `Halt: ` with an empty scraped line, reddening two pre-existing tests of the
# fallback path (U2, T4). Read the variables after calling it as a command.
#
# MEMOISED per shell context. Reset lives at the `SUBTYPE` assignment site, not
# here, so one session yields one answer by construction rather than by the next
# editor remembering. What the memo buys is idempotence and one scrape instead of
# two; what guarantees the two consumers AGREE is that there is only one resolver
# (pinned by a scan in test-dispatch-lib.sh) fed by inputs that do not change
# between them — not the memo, which a subshell boundary can still discard.
#
# COST, NAMED: the memo is process-scoped and dispatch-lib is sourced once per
# dispatch, for one session — so the scope is right. A future caller handling two
# sessions in one process would read the first session's answer; hence the
# explicit name and this note.
#
# `_HALT_GUARDRAIL_LINE` carries the whole scraped line because the caller needs
# it for PRESENTATION (`Halt: <line>`), and re-scraping stderr there would put a
# second reader of the same bytes back into this file — the divergence above with
# extra steps.
#
# Reads: SUBTYPE, STDERR_FILE, LOG_ID. Writes: _HALT_SUBTYPE_RESOLVED (the
#        subtype, empty when the session left no halt signal at all),
#        _HALT_GUARDRAIL_LINE.
_resolve_halt_subtype() {
    local stderr_path _candidate
    # `+x` and not `:-`: an EMPTY resolution is a resolution — "this session
    # left no halt signal" — and must not be recomputed as though unasked.
    [ -n "${_HALT_SUBTYPE_RESOLVED+x}" ] && return 0
    _HALT_GUARDRAIL_LINE=""

    # The structured result first. claude-pilot puts the guardrail name in
    # `.subtype` and its detail in `.termination_reason` (agent.py:155-162),
    # which is more reliable than scraping stderr and is the only signal that
    # distinguishes a guardrail abort from an SDK limit. This precedence is the
    # pre-existing one, moved here unchanged.
    if [ -n "${SUBTYPE:-}" ]; then
        _HALT_SUBTYPE_RESOLVED="$SUBTYPE"
        return 0
    fi

    # Fallback for a result without a subtype: scrape the `[guardrail]` line.
    # Prefer the stderr still in hand; the persisted copy may not exist yet
    # if the mkdir/scrub at the top of this run failed.
    # KTD3: stderr only enriches. STATUS is the classification, so a missing
    # or unreadable copy degrades the text and never the verdict — both
    # 2026-08-28 tasks had no .log file at all, and a fail-closed read here
    # would have hidden the entire class.
    _pilot_log_dir; stderr_path="$_PILOT_LOG_DIR/${LOG_ID:-}.stderr"
    for _candidate in "${STDERR_FILE:-}" "$stderr_path"; do
        [ -n "$_candidate" ] && [ -f "$_candidate" ] && [ -r "$_candidate" ] || continue
        _HALT_GUARDRAIL_LINE=$(sed 's/\x1b\[[0-9;]*[mK]//g' "$_candidate" 2>/dev/null \
            | grep -m1 '\[guardrail\]' || true)
        [ -n "$_HALT_GUARDRAIL_LINE" ] && break
    done
    # mika#2149 (C-4): the scraped line feeds the same table, so a halt is never
    # classed `unknown` for having arrived by the other channel. The ANSI strip
    # above already ran; ui.py:113 writes `[guardrail] <name>: <detail>`.
    if [ -n "$_HALT_GUARDRAIL_LINE" ]; then
        _HALT_SUBTYPE_RESOLVED=$(printf '%s\n' "$_HALT_GUARDRAIL_LINE" \
            | sed -n 's/.*\[guardrail\] \([a-z0-9_]*\):.*/\1/p')
    else
        _HALT_SUBTYPE_RESOLVED=""
    fi
}

_classify_terminated_session() {
    local mode="${1:-full}"
    local cause guardrail=""
    local halt_subtype="" halt_row halt_family halt_hint halt_meaning halt_lines

    # mika#2539: the subtype comes from the one resolver, so this banner and the
    # rescue commit subject cannot disagree about the same halt. Called as a
    # command and read out of its variables — NOT `$(...)`, which would run it in
    # a subshell and lose the scraped line the `Halt:` rendering below needs. The
    # `Halt:` PRESENTATION stays here: it is this function's business, and the two
    # branches below render the two channels differently on purpose.
    _resolve_halt_subtype
    halt_subtype="${_HALT_SUBTYPE_RESOLVED:-}"
    guardrail="${_HALT_GUARDRAIL_LINE:-}"

    if [ -n "${SUBTYPE:-}" ]; then
        # mika#2149 (C-3): `api_error_status` is a qualifier, inserted only when
        # the result carried it.
        cause="Halt: ${SUBTYPE}${API_ERROR_STATUS:+ (HTTP ${API_ERROR_STATUS})}${TERMINATION_REASON:+ — ${TERMINATION_REASON}}"
    elif [ -n "$guardrail" ]; then
        cause="Halt: ${guardrail}"
    else
        cause="Halt: cause not recorded — no subtype on the result and no [guardrail] line in stderr."
    fi

    # mika#2149 (C-2): two stable prefixes after `Halt:`, in both modes — same
    # contract as `Outcome:` and `RECOVERY_PENDING:` (one line, one prefix,
    # `grep -m1` suffices). An empty halt_subtype (no JSON subtype, no
    # [guardrail] line) goes through the `*)` arm and is said as such.
    halt_row=$(_halt_family "$halt_subtype")
    halt_family=${halt_row%%|*}
    halt_hint=${halt_row#*|}; halt_hint=${halt_hint%%|*}
    halt_meaning=${halt_row##*|}
    # R-4, the drift line — written where it persists (mika#2149 review, #1).
    # `$STDERR_FILE` is still on disk here and the callback's 10 KB tail is
    # built from it a few lines after this function returns; `$PERSISTENT_STDERR`
    # was already written once, so append — the mika#2165 shape at
    # `pilot_log_guard.missing`. An EMPTY subtype is "cause not recorded",
    # already said on the Halt: line and not an upstream drift, so it stays
    # silent: only a non-empty stranger is worth the grep hit.
    if [ "$halt_family" = "unknown" ] && [ -n "$halt_subtype" ]; then
        printf 'dispatch-lib: halt_family.unknown subtype=%s\n' "$halt_subtype" \
            | tee -a "${STDERR_FILE:-/dev/null}" "${PERSISTENT_STDERR:-/dev/null}" >&2 2>/dev/null || true
    fi
    halt_lines="Halt class: ${halt_family} — ${halt_meaning}
Retry hint: ${halt_hint} — $(_halt_hint_meaning "$halt_hint")"

    if [ "$mode" = "banner" ]; then
        printf '%s' "PIPELINE FAILURE: the claude-pilot session was terminated before it finished, but it left work behind. Everything below was produced by an incomplete session — treat it as unvalidated.

Session: ${SESSION_ID:-unknown}
Turns: ${TURNS:-unknown}
Duration: ${DURATION:-unknown}ms
${cause}
${halt_lines}
Commits: ${PRE_RUN_HEAD:-unknown}..${POST_RUN_HEAD:-unknown}"
        return 0
    fi

    printf '%s' "PIPELINE FAILURE: the claude-pilot session was terminated before it produced any work. This is a session failure, not a content failure.

Session: ${SESSION_ID:-unknown}
Turns: ${TURNS:-unknown}
Duration: ${DURATION:-unknown}ms
${cause}
${halt_lines}

HEAD did not move and the worktree is clean, so nothing was written to the branch and the architect was never invoked. There is no plan and no verdict to go looking for. The cause is upstream of grooming — the pilot never got far enough to do its work. The 'Halt class:' line above is what names it, and it is the only line here that does: this paragraph cannot tell you which kill this was. One stall cause has been traced to its end — claude-pilot#177 (CLOSED 2026-09-11), where the content_block_stop of a tool_use block closed the model-wait window its own tool result had just opened, leaving a turn 300s of budget instead of 900s. The auth lineage this text used to name was refuted by measurement on 2026-08-29 (mika#2029). The kill classes, and what each one rules out: docs/solutions/dev-loop/.

Outcome: PIPELINE_INCOMPLETE — pilot session terminated by claude-pilot before producing work."
}

# Compose the note a successful rescue commit leaves behind (mika#2031 R6).
#
# A rescue that preserves the content but says nothing is nearly as bad as a
# deletion: `Saved working directory and index state WIP on main` tells nobody
# there is anything to go and get. So the note names all three of what, where,
# and how to reach it — the files that were staged, the rescue commit's sha, and
# the branch it sits on. `_push_branch` reports the remote leg separately.
#
# Args: $1 = newline-separated rescued file list
#       $2 = "" | " + mika#1296" (the cargo-fmt retry path's provenance)
# Reads: SKILL, WORKTREE_DIR, BRANCH, PILOT_EXIT.
_compose_rescue_note() {
    local _files="$1" _extra="${2:-}" _sha
    _sha=$(git -C "$WORKTREE_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown)

    if [ "$SKILL" = "dev-groom" ]; then
        # NOT a PIPELINE FAILURE (mika#2031 R7): the rescue did its job and the
        # architect pass can still run against the now-committed plan. Preserve
        # first, unblock second — this is the second half reporting the first.
        printf '%s' "dispatch-lib (mika#2031${_extra}): uncommitted grooming content preserved before anything else ran.
Rescued into commit ${_sha} on branch ${BRANCH:-<unknown>}.
Files rescued:
${_files}
The pilot wrote this and never committed it, so no branch and no remote held a
copy — the next dispatch's worktree removal would have destroyed it. It is on
the branch now; _push_branch publishes it and grooming continues from there."
    else
        printf '%s' "PIPELINE FAILURE: claude-pilot exited ${PILOT_EXIT:-unknown} with HEAD unchanged — dirty worktree detected and auto-committed (mika#1282${_extra} recovery).
Rescued into commit ${_sha} on branch ${BRANCH:-<unknown>}.
Files rescued:
${_files}"
    fi
}

# The scaffold paths every rescue staging gesture excludes, written ONCE
# (mika#2348 D2). Each entry was added by a distinct incident, and by the time
# mika#2348 read this file the four-entry list had been copied verbatim to five
# sites:
#   - .claude/commands/            slash-command snapshots from mika-platform
#                                  (mika#1288)
#   - .claude/claude-pilot.json    relay config cp'd from $PLATFORM_DIR at :489.
#                                  Without this one the rescue re-introduces the
#                                  intentional deletion that shipped in PR #1348
#                                  (mika#1193 Phase C) — the founding incident
#                                  for mika#1419.
#   - .claude/settings.local.json  the worktree permission allowlist. Since
#                                  mika#3030 it is BUILT by
#                                  `_seed_worktree_settings_allowlist`, not
#                                  cp'd from the operator's session — so it is
#                                  if anything more clearly ours and not the
#                                  pilot's work. The exclusion is unchanged:
#                                  cm#5 (2026-06-16) produced PR #16 whose only
#                                  "rescued" content was a 143-line allowlist
#                                  leak (mika#1552 founding incident).
#   - .claude/*.local.*            general guard for the .env-class of
#                                  operator-machine-specific Claude-local files.
#   - followup-issue*.md           a follow-up ticket body the pilot wrote for
#     (root only)                  `gh issue create --body-file` and never
#                                  filed. TWO of them reached `main` through
#                                  THESE VERY SITES, and the commit messages say
#                                  so: `b99c6219` (`wip(mika#2317): trailing
#                                  content after pilot end_turn`) carried
#                                  `followup-issue-body.md`, `50e98793`
#                                  (`wip(mika#2309): impl staged by post-flight
#                                  recovery`) carried `followup-issue.md`
#                                  (mika#2760).
#   - groom-brief-*.md            an architect-pass groom brief. The groom
#     (root only)                  commands prescribe writing it under `/tmp`,
#                                  which the sandbox permission-policy refuses
#                                  (mika#2211), so the pilot falls back to the
#                                  worktree root. `4dcb2c65` (2026-05-19) shipped
#                                  `groom-brief-mika-789-pass2.md` that way and
#                                  it sat on `main` for five months
#                                  (mika#2760; prescriptions tracked in
#                                  senara-solutions/mika-platform#207).
# None of them is pilot-authored content.
#
# WHY THE LAST TWO ARE `:(exclude,glob)` AND NOT `:!`. Measured 2026-10-18: with
# no `glob` magic, git applies `fnmatch` WITHOUT `FNM_PATHNAME`, so the `*`
# traverses `/` and `:!followup-issue*.md` also swallows a whole directory named
# `followup-issue-*` — pilot content, silently dropped. `glob` anchors the
# pattern to a single path segment, which is the root-only exclusion this asks
# for; a nested `sub/followup-issue.md` stays staged. Mixing the two forms in one
# invocation was measured green (pathspec magic is per-entry, not global), so the
# four historical entries above are left exactly as they are.
#
# A fifth copy would diverge — that is exactly the drift class that produced
# mika#2348's T1: the mika#1383 block says "Same exclusion pattern as mika#1282",
# which is true of this pathspec and was false of the formatting beside it.
RESCUE_EXCLUDE_PATHSPEC=(':!.claude/commands/' ':!.claude/claude-pilot.json' ':!.claude/settings.local.json' ':!.claude/*.local.*' ':(exclude,glob)followup-issue*.md' ':(exclude,glob)groom-brief-*.md')

# Format the staged Rust and re-stage it, for a caller that is about to commit
# (mika#1336, extracted and generalized by mika#2348 D2).
#
# WHY THIS IS A FUNCTION. mika#1336 wrote this block inline in
# _rescue_dirty_worktree, and the sibling rescue site — mika#1383's trailing
# content, twelve hundred lines below — never received it. So PR #2344 shipped an
# unformatted `wip(` commit, the CI `Check` job failed on `cargo fmt --all
# --check`, and an operator paid for it by hand (d062f716, "cargo fmt seul").
# Two sites staging pilot Rust and one of them formatting it is the shape the
# defect took; one callee is the shape that cannot drift.
#
# FAIL-SAFE, ALWAYS (mika#2348 D4). `cargo fmt` fails on syntactically invalid
# Rust, and a pilot interrupted mid-file produces exactly that. The rescue is
# salvage, not a gate (mika#1685): a failed fmt leaves CI red, which is the state
# of the world today and costs nothing, whereas a hard failure here would lose
# the pilot's content outright. So: say so, continue, let the caller commit.
#
# Gated on staged *.rs so a docs-only or non-Rust pilot pays no cargo startup.
# Reads: WORKTREE_DIR. Writes: the index (stages the reformatted files).
_fmt_and_stage_rust() {
    git -C "$WORKTREE_DIR" diff --cached --name-only 2>&9 | grep -q '\.rs$' || return 0

    local _fmt_out _fmt_rc
    # `if _x=$(…); then rc=0; else rc=$?; fi` rather than a plain assignment
    # followed by `$?`: the handlers source this file under `set -e`, where a
    # failing command substitution inside an assignment terminates the dispatch
    # outright (same reason as _rescue_verify_pipeline's own note).
    if _fmt_out=$( (cd "$WORKTREE_DIR" && cargo fmt --all) 2>&1 ); then _fmt_rc=0; else _fmt_rc=$?; fi
    if [ "$_fmt_rc" -ne 0 ]; then
        echo "rescue_fmt_failed: cargo fmt exited ${_fmt_rc} — rescue continues with unformatted content (worktree=${WORKTREE_DIR}): ${_fmt_out}" >&2
    elif [ -n "$_fmt_out" ]; then
        echo "NOTE: proactive cargo fmt: ${_fmt_out}" >&2
    fi

    # Same exclusion pathspec as the caller's own `git add`: a path the rescue
    # refuses to stage must not re-enter through the post-fmt re-add.
    git -C "$WORKTREE_DIR" add -u -- "${RESCUE_EXCLUDE_PATHSPEC[@]}" 2>&9
}

# Normalize Rust the PILOT ITSELF committed, before the branch is published
# (mika#2348, closes T2).
#
# WHY A SECOND FUNCTION, AND WHY IT IS NOT AT THE COMMIT LEVEL. mika#2348 was
# filed with two pieces of evidence, and only one of them comes from a rescue
# path at all: PR #2345's unformatted commit is `0931d86c`, an ORDINARY commit
# written by the pilot session — no `wip(` prefix, no rescue anywhere near it.
# The `lefthook` `rust-fmt` gate that should have caught it is declared in
# `lefthook.yml` and IS NOT INSTALLED on the dispatch machine (no `.git/hooks/`,
# no `core.hooksPath` in any scope), so it has never run. A remedy confined to
# the rescue sites would close #2344 and leave #2345 entirely open.
#
# Installing lefthook is deliberately NOT the fix here: it would re-arm
# `rust-clippy` as a pre-commit gate, which mika#1685 refused on this path with
# measurements — a one-line clippy nit rejecting a rescue commit and stranding a
# 29-turn pilot was the modal loop-wedge cause (n>=3 on 2026-06-30, Mika Prime
# bearing the same day ~16:32Z). This normalizes AFTER every producer instead of
# gating each one.
#
# PERIMETER (mika#2348 D3). `cargo fmt --all` walks the whole workspace, and
# since no hook runs it is plausible that `main` already carries unformatted
# files unrelated to this branch. Only files inside the branch's own diff are
# committed; everything else the fmt touched is restored. Named cost, accepted: a
# file left unformatted on `main` and untouched by this branch stays unformatted.
# That is the ticket's perimeter, and CI will say so on the PR that does touch it.
#
# A FILE THE PILOT LEFT DIRTY IS NEVER TOUCHED. This runs before the mika#1383
# Phase A block, so the worktree may still carry the pilot's uncommitted trailing
# content. Those paths are captured BEFORE the fmt and are then neither staged
# (that would steal content into a `style()` commit) nor restored (that would
# destroy it). They are left dirty — reformatted, which is what Phase A wants
# anyway, and it commits them a few lines later.
#
# Reads: WORKTREE_DIR, SKILL, REPO, ISSUE_NUM, BRANCH.
# Writes: POST_RUN_HEAD (advanced past the style commit so the push sees it),
#         RESCUE_COMMITS (via _record_rescue_commit).
_normalize_committed_rust() {
    [ -n "${WORKTREE_DIR:-}" ] && [ -n "${REPO:-}" ] || return 0
    case "${SKILL:-}" in
        dev-pilot|dev-groom) ;;
        *) return 0 ;;
    esac

    # The branch perimeter, resolved first: it is also the cheap gate. No Rust in
    # the branch diff means nothing this function could ever commit, so a
    # docs-only branch pays no cargo startup.
    local _base _branch_files
    _base=$(git -C "$WORKTREE_DIR" merge-base origin/main HEAD 2>&9) || _base=""
    if [ -z "$_base" ]; then
        # Fail-safe: with no base there is no perimeter, and a normalization that
        # cannot tell in-branch from out-of-branch would commit the workspace.
        echo "rescue_fmt_skipped: no merge-base with origin/main — post-flight fmt normalization skipped (branch=${BRANCH:-<unknown>})" >&2
        return 0
    fi
    _branch_files=$(git -C "$WORKTREE_DIR" diff --name-only "${_base}..HEAD" 2>&9)
    grep -q '\.rs$' <<<"$_branch_files" || return 0

    # Captured BEFORE the fmt: everything already dirty belongs to the pilot.
    # `git status --porcelain` (not `git diff`) so a staged-but-uncommitted path
    # counts too — _rescue_dirty_worktree can leave the index populated when its
    # own commit failed.
    local _pre_dirty
    _pre_dirty=$(git -C "$WORKTREE_DIR" -c core.quotePath=false status --porcelain 2>&9 | cut -c4-)

    local _fmt_out _fmt_rc
    if _fmt_out=$( (cd "$WORKTREE_DIR" && cargo fmt --all) 2>&1 ); then _fmt_rc=0; else _fmt_rc=$?; fi
    if [ "$_fmt_rc" -ne 0 ]; then
        # D4 again: say it, change nothing. CI stays red, which is today's state.
        echo "rescue_fmt_failed: cargo fmt exited ${_fmt_rc} during post-flight normalization — nothing normalized (worktree=${WORKTREE_DIR}): ${_fmt_out}" >&2
        return 0
    fi

    local _touched _file _staged=0
    _touched=$(git -C "$WORKTREE_DIR" -c core.quotePath=false diff --name-only 2>&9)
    while IFS= read -r _file; do
        [ -n "$_file" ] || continue
        # The pilot's own dirty content — not ours to stage, not ours to destroy.
        grep -qxF -- "$_file" <<<"$_pre_dirty" && continue
        if grep -qxF -- "$_file" <<<"$_branch_files"; then
            git -C "$WORKTREE_DIR" add -- "$_file" 2>&9 && _staged=1
        else
            # Out of perimeter (D3): unformatted on main, untouched by this
            # branch. Put it back rather than inflate an already fragile PR.
            git -C "$WORKTREE_DIR" checkout -- "$_file" 2>&9 || true
        fi
    done <<<"$_touched"

    # The no-op half, and it is the half that is easy to forget: a tree that was
    # already fmt-clean produces NO commit. A normalization that fires
    # unconditionally is indistinguishable from one that never fires.
    [ "$_staged" -eq 1 ] || return 0
    if git -C "$WORKTREE_DIR" diff --cached --quiet 2>&9; then
        return 0
    fi

    local _count
    _count=$(git -C "$WORKTREE_DIR" diff --cached --name-only 2>&9 | grep -c '' || true)

    # --no-verify for the same reason as every other rescue commit (mika#1685):
    # this path exists precisely because the commit-level gate does not run, and
    # a normalization blocked by a clippy nit would be a gate wearing a fix's
    # clothes.
    if git -C "$WORKTREE_DIR" commit -m "style(${REPO}#${ISSUE_NUM}): normalisation cargo fmt post-flight (mika#2348)

The pilot committed Rust that \`cargo fmt --all -- --check\` rejects, and no
pre-commit hook is installed on the dispatch machine to have stopped it. Scoped
to this branch's own diff (mika#2348 D3)." --no-verify 2>&9; then
        _record_rescue_commit
        POST_RUN_HEAD=$(git -C "$WORKTREE_DIR" rev-parse HEAD 2>/dev/null || true)
        echo "rescue_fmt_normalized: ${_count} file(s) reformatted into a style() commit on branch ${BRANCH:-<unknown>} (mika#2348)" >&2
    else
        # Fail-open: the content is committed and pushable either way; only the
        # formatting is lost, and CI will name it on the PR.
        echo "rescue_fmt_failed: style() commit failed — branch left unformatted (branch=${BRANCH:-<unknown>})" >&2
    fi
}

# Name WHY the pilot left a dirty worktree without committing (mika#2539).
#
# THE DEFECT THIS CLOSES. Both rescue commits below used to carry one generic
# subject, so git history could not tell apart two sessions whose causes were
# opposite: #2532 was stopped by a terminal classifier deny at turn 62, #2536 hit
# the 150-turn ceiling. Same words, different organ to go and repair. Since the
# 150-turn ceiling stays and iterate-from-wip is the nominal R-class route
# (Prime + Vincent, 2026-09-26), the cause is the thing the history has to carry.
#
# DERIVED, NOT REDECLARED — this is the whole design. The four tokens the ticket
# proposed would have been a SECOND classification of a signal `_halt_family`
# already classifies, and a second table is a dated debt: it would sit outside
# test-dispatch-lib.sh's T6 drift guard, so a subtype added upstream would redden
# `_halt_family` and pass SILENTLY here. mika#2158 measured that exact shape —
# `auto_pull.rs` carried a regex commented "Mirrors GROOMED_VERDICT_RE" that
# followed neither of the two widenings after it, and promotion and dispatch
# routing answered the same question differently for months. So this function
# enumerates only the two cases that are NOT halt families and delegates
# everything else; T6 covers the token because the token IS `_halt_family`'s
# output. A scan in test-dispatch-lib.sh refuses any upstream subtype name in
# this body, because that is the one form a second table would take.
#
# THE POPULATION IS PARTITIONED, and that is not scope creep. `_halt_family`
# distinguishes nine families; the ticket's four tokens had room for three, and
# the other six would have landed in a token the ticket glosses "cause NOT
# identified" — of sessions whose cause is identified and named. That is the
# mika#2304 shape (a field that asserts, with authority, what did not happen),
# i.e. this ticket's own defect moved one notch. The ticket writes "distinguishing
# AT LEAST", so the licence to go wider is in its letter.
#
# RANK 1 IS A PRECEDENCE THIS FILE ALREADY SETTLED. #2532 carries TWO signals:
# a terminal deny AND a silent session. The deny is the CAUSE (the pilot was
# prevented), the silence its CONSEQUENCE (it then went mute), so reporting the
# halt family would send the operator to the wrong organ. `_post_flight_recovery`
# already ranks these the same way — its Class C branch puts the deny ahead of
# the drift message, under a comment saying THE ORDER OF THE CONJUNCTS IS
# LOAD-BEARING and with two tests measuring its position. Taken as-is, not
# invented here.
#
# Lethality is REQUIRED at rank 1, for the same reason Class C requires it: a
# non-terminal deny is annexed as a note, never treated as the cause. Without the
# condition, a session that SURVIVED a deny and then hit the turn ceiling would
# read `policy_deny` — false, and false on the commonest case (mika#2493 measured
# 1093 non-terminal denies against 62 terminal).
#
# Rank 1 deliberately does NOT carry Class C's third conjunct `[ -z "$VALID_PLAN" ]`.
# There it guards a verdict about the SESSION ("one that delivered cannot be
# labelled by a deny"); here the question is why the pilot did not COMMIT, and a
# terminal deny is that answer even when a plan was written to disk. Worse, the
# uncommitted-plan-on-disk case is precisely the dev-groom population this rescue
# exists for — `_find_issue_plan` walks the filesystem — so importing the conjunct
# would disarm rank 1 on exactly the sessions it is meant to explain.
#
# Reads: POLICY_DENY, POLICY_DENY_LETHALITY (both set by _post_flight_recovery's
#        policy-deny pre-check, which always runs before the rescue: the rescue's
#        own PRE=POST guard is strictly narrower than that block's condition).
# Prints one snake_case token on stdout. Casing follows `_halt_family` — mixing
# kebab- and snake_case would split one population in two at read time, which is
# what scripts/canonical-tokens.tsv (mika#2201) exists to prevent.
_rescue_cause_token() {
    local _subtype _family

    # Rank 1 — the deny is the cause; whatever halt followed is its consequence.
    if [ -n "${POLICY_DENY:-}" ] && [ "${POLICY_DENY_LETHALITY:-}" = "terminal" ]; then
        printf '%s' "policy_deny"
        return 0
    fi

    # Called as a command, read out of its variable — see the resolver's own note
    # on why it publishes rather than prints.
    _resolve_halt_subtype
    _subtype="${_HALT_SUBTYPE_RESOLVED:-}"

    # Rank 4 — no halt signal at all: the session did not halt. Distinct from
    # rank 3 below, and keeping them apart IS the partition above made
    # executable: merged, "halted for a reason outside our table" and "never
    # halted" become one word, which is the very confusion this ticket closes.
    if [ -z "$_subtype" ]; then
        printf '%s' "no_halt_signal"
        return 0
    fi

    # Ranks 2 and 3 — one table, consulted, never copied. The discriminant is the
    # one `_classify_terminated_session` already uses for its drift line.
    _family=$(_halt_family "$_subtype"); _family=${_family%%|*}
    if [ -z "$_family" ] || [ "$_family" = "unknown" ]; then
        printf '%s' "halt_unmapped"
        return 0
    fi
    printf '%s' "$_family"
}

# Preserve a zero-commit session's uncommitted content, then let the caller
# unblock on it (mika#1282; opened to dev-groom by mika#2031).
#
# WHY dev-groom belongs here. A dev-groom pilot killed after writing its plan but
# before `git commit` has nothing staged, nothing committed, nothing pushed —
# and `_set_up_worktree` force-removes the worktree on the next dispatch of the
# same branch. Uncommitted work is the most fragile form the loss takes: it
# exists in exactly one place. `_find_issue_plan` searches the worktree
# filesystem, so within a single run the plan is still *found*; the loss happens
# between runs. Grooming is also the phase most exposed — first dispatch on a
# fresh branch, whole output one markdown file, ~45 minutes and an architect
# pass to redo.
#
# ORDER IS THE POINT: preserve first, unblock second. This runs from
# _post_flight_recovery, ahead of _check_pilot_force_push, _iterate_groom_loop
# and _push_branch, and the destructive worktree removal is a *next*-dispatch
# event. A rescue that started by cleaning up so it could carry on would have
# inverted the priority.
#
# No-op on a clean tree — for every skill. A rescue that fires unconditionally is
# indistinguishable from one that never fires, so the clean-tree case is asserted
# in tests/test_dev_groom_dirty_rescue.sh alongside the dirty-tree case.
#
# Reads: WORKTREE_DIR, SKILL, PRE_RUN_HEAD, POST_RUN_HEAD, REPO, ISSUE_NUM,
#        BRANCH, SESSION_ID, PILOT_EXIT.
# Writes: POST_RUN_HEAD (advanced past the rescue commit so _push_branch sees
#         it), RESULT, RESCUED_DIRTY_WORKTREE (dev-pilot only).
_rescue_dirty_worktree() {
    # This is dispatch-lib exercising its structural git-workflow ownership per
    # the content/workflow split (mika#1271 architect verdict;
    # pilot-vs-substrate-contract-split-2026-05-25.md).
    # repo#number mode only — the commit subject interpolates REPO/ISSUE_NUM,
    # and free-text dispatches have no worktree to rescue from anyway.
    [ -n "$WORKTREE_DIR" ] && [ -n "$REPO" ] || return 0
    case "$SKILL" in
        dev-pilot|dev-groom) ;;
        *) return 0 ;;
    esac
    # Zero-commit sessions only. A session that did commit is the mika#1383
    # trailing-content path's business, not this one's.
    [ "${PRE_RUN_HEAD:-}" = "${POST_RUN_HEAD:-}" ] || return 0

    DIRTY_FILES=$(git -C "$WORKTREE_DIR" status --porcelain 2>/dev/null | head -20)
    [ -n "$DIRTY_FILES" ] || return 0

    # Commit subject names what was salvaged, and WHY the pilot never committed
    # it (mika#2539). The `commit -m "wip(` literal on both sites below is
    # load-bearing for test_rescue_commit_no_verify.sh's static guard — keep the
    # interpolation after it, not around it.
    #
    # mika#2539: the cause token is inserted BETWEEN the `wip(<repo>#<n>): `
    # prefix and the existing tail, and that placement carries three properties.
    # It is visible in `git log --oneline` before any truncation, which is the
    # point of the ticket; the tail is left word-for-word, so every downstream
    # consumer of this subject is untouched (the `^wip\(` anchor in
    # self-dev-webhook-qa, the three `commit -m "wip(` sites the static guard
    # counts); and test_dev_groom_dirty_rescue.sh's two `assert_contains` on that
    # tail stay green unmodified, which makes them the non-regression control of
    # the placement rather than tests to go and edit.
    local _rescue_what _rescue_cause
    _rescue_cause=$(_rescue_cause_token)
    if [ "$SKILL" = "dev-groom" ]; then
        _rescue_what="rescue ${_rescue_cause} — plan staged by post-flight recovery (mika#2031)"
    else
        _rescue_what="rescue ${_rescue_cause} — impl staged by post-flight recovery (mika#1282)"
    fi

    # Stage all dirty files EXCEPT the worktree-scaffold paths copied by
    # _set_up_worktree. The list and the incident behind each entry live on
    # RESCUE_EXCLUDE_PATHSPEC (mika#1288, mika#1419, mika#1552; extracted by
    # mika#2348 D2).
    git -C "$WORKTREE_DIR" add -A -- "${RESCUE_EXCLUDE_PATHSPEC[@]}" 2>&9

    # Guard: if pathspec exclusion left nothing staged, skip the rescue
    # commit. Handles the edge case where the pilot wrote ONLY to scaffold
    # paths (mika#1288, mika#1419).
    if git -C "$WORKTREE_DIR" diff --cached --quiet 2>&9; then
        # mika#2503: name what was ACTUALLY excluded, not a hardcoded list. The
        # message used to read "contained only scaffold paths
        # (.claude/commands/, .claude/claude-pilot.json)" whatever the worktree
        # held, so an operator reading it after a pilot wrote 28 files of build
        # artefacts went looking in the wrong place.
        #
        # `--untracked-files=all`, not DIRTY_FILES: the probe above collapses a
        # wholly-untracked directory to a single `?? .claude/` entry, which is
        # true but names no file an operator can go and look at. The index is
        # empty at this point, so everything listed here was excluded. Re-reading
        # status costs one local call on a branch that is already rare.
        echo "NOTE: nothing left to stage after exclusions — no pilot content to rescue. Excluded: $(git -C "$WORKTREE_DIR" status --porcelain --untracked-files=all 2>/dev/null | head -20 | tr '\n' '|')" >&2
        RESCUED_DIRTY_WORKTREE=0
    else
        # Compute accurate rescued-files list for the rescue note.
        # DIRTY_FILES (from git status --porcelain) includes
        # excluded scaffold paths; RESCUED_FILES reflects what was actually
        # staged and will be committed.
        RESCUED_FILES=$(git -C "$WORKTREE_DIR" diff --cached --name-only 2>&9)

        # Proactive formatting (mika#1336): the dominant rescue-failure class is
        # pilot-authored Rust that was never `cargo fmt`-ed, so the commit ships
        # content the CI `Check` job rejects. The body moved to
        # _fmt_and_stage_rust in mika#2348 so the mika#1383 site below can call
        # the same one — this call is byte-for-byte the previous behaviour and is
        # the negative control of that extraction.
        _fmt_and_stage_rust

        # Attempt rescue commit — capture stderr for hook-failure diagnosis (mika#1296).
        # mika#1341: scratch file MUST live outside the worktree tree, NOT under
        # "$WORKTREE_DIR/.git/". In a linked worktree (every autonomous dev-pilot run)
        # ".git" is a FILE (a `gitdir:` pointer), not a directory — so a redirect into
        # "$WORKTREE_DIR/.git/<name>" fails to OPEN (ENOTDIR). A failed output redirect
        # means `git commit` never runs and exits non-zero with no captured output,
        # producing the "non-rustfmt empty-capture" PIPELINE FAILURE with HEAD unchanged.
        # `mktemp` keeps the original intent (off the working tree, away from .iterate/)
        # while guaranteeing a real, writable path in both linked and non-linked checkouts.
        # Named template preserves the descriptive "mika-rescue-commit-err" scratch name.
        # NOTE: the literal token "mika-rescue-commit-err" is also a sed anchor in
        # test-dispatch-lib.sh (rescue-block extraction); renaming it breaks those tests.
        RESCUE_COMMIT_ERR="$(mktemp "${TMPDIR:-/tmp}/mika-rescue-commit-err.XXXXXX")"

        # mika#1310: capture BOTH stdout and stderr. Lefthook
        # pre-commit hooks print their summary + failure marks
        # to stdout (not stderr); a `2>` redirect alone captured
        # an empty file and the operator saw "Hook output:"
        # blank on every false-positive rejection. Combined
        # `>file 2>&1` captures the full lefthook decoration
        # block including ⛔ failure lines.
        #
        # mika#1685: rescue commits bypass the pre-commit hook
        # (--no-verify) BY DESIGN. The rescue path's purpose is to
        # SALVAGE pilot work for operator review, not to gate it on
        # lint. lefthook runs rust-clippy on pre-commit; a single
        # clippy nit (one-line typo like `repeat().collect()`) would
        # otherwise reject the rescue commit and strand a 29-turn,
        # $4-cost pilot's work as a dead block (modal loop-wedge
        # cause, n=3+ on 2026-06-30). CI re-runs cargo fmt --check +
        # clippy on the resulting draft PR (ci.yml; wip-staleness-check
        # re-clippies wip-rescue drafts when main moves), so the LINT
        # signal still surfaces at the right layer — for the operator
        # and the autonomous-loop's clippy-fix-retry path, not as a
        # hard pre-commit block.
        #
        # TRADE-OFF, by design: --no-verify is all-or-nothing, so it
        # ALSO skips lefthook's no-secrets + no-large-files gates,
        # which CI does NOT replicate today (mika#1689 tracks adding a
        # CI secret-scan net). Accepted because the rescue output is a
        # DRAFT PR (operator-gated, never auto-merged), the secret-prone
        # scaffold paths are already excluded from staging above, and
        # secrets are scrubbed at the DB/tool-call layer. Do NOT remove
        # --no-verify here without first moving the LINT gate somewhere
        # the rescue path can still open its draft PR.
        # Mika Prime bearing 2026-06-30 ~16:32Z ratified this as the
        # wedge-cause fix (Concern 2, ahead of mika#1058).
        if git -C "$WORKTREE_DIR" commit -m "wip(${REPO}#${ISSUE_NUM}): ${_rescue_what}

Content written by pilot session ${SESSION_ID:-unknown} but git commit was never invoked.
Auto-rescued by dispatch-lib dirty-worktree detection.
Scaffold paths excluded (mika#1288, mika#1419)." --no-verify > "$RESCUE_COMMIT_ERR" 2>&1; then
            # Commit succeeded on first try — proceed normally
            rm -f "$RESCUE_COMMIT_ERR"

            # mika#2151: this commit will enter whatever PR the branch carries.
            # Record it now; _signal_rescue_into_open_pr says so after the push.
            _record_rescue_commit

            # Update POST_RUN_HEAD so _push_branch sees new commits
            POST_RUN_HEAD=$(git -C "$WORKTREE_DIR" rev-parse HEAD 2>/dev/null || true)

            # Name what was preserved and where (mika#2031 R6): a silent
            # rescue is nearly as bad as a deletion — nobody knows there is
            # anything to recover.
            RESULT="$(_compose_rescue_note "$RESCUED_FILES" "")

${RESULT}"

            # Mark for draft PR creation in Unit 2 — dev-pilot only.
            # dev-groom's output is a plan on the branch, not a PR (mika#2031 R4).
            case "$SKILL" in dev-pilot) RESCUED_DIRTY_WORKTREE=1 ;; esac
        elif grep -q "rust-fmt\|cargo fmt\|rustfmt" "$RESCUE_COMMIT_ERR" 2>/dev/null; then
            # mika#1685 (AC4, kept-and-noted): with --no-verify on the
            # initial commit above, the pre-commit hook no longer runs,
            # so this fmt-rejection branch is now effectively unreachable
            # on hook grounds. Retained defensively rather than removed —
            # the retry commit below also carries --no-verify so the path
            # stays consistent if a future change reintroduces a hook.
            # Pre-commit rust-fmt hook rejected — auto-fix and retry (mika#1296).
            # Capture cargo fmt stderr so it surfaces in the PIPELINE FAILURE message
            # if the retry also fails (review-guide.md § Single Responsibility — failure
            # paths must surface all available diagnostic information).
            CARGO_FMT_ERR=""
            echo "NOTE: rescue commit rejected by rust-fmt hook — running cargo fmt and retrying" >&2
            CARGO_FMT_ERR=$( (cd "$WORKTREE_DIR" && cargo fmt --all) 2>&1 ) || true
            # Same exclusion pathspec as the initial `git add -A` above —
            # scaffold paths stay excluded on the post-fmt retry path too.
            git -C "$WORKTREE_DIR" add -A -- "${RESCUE_EXCLUDE_PATHSPEC[@]}" 2>&9

            # mika#1310: capture both stdout+stderr (see above).
            if git -C "$WORKTREE_DIR" commit -m "wip(${REPO}#${ISSUE_NUM}): ${_rescue_what}

Content written by pilot session ${SESSION_ID:-unknown} but git commit was never invoked.
Auto-rescued by dispatch-lib dirty-worktree detection (cargo fmt applied).
Scaffold paths excluded (mika#1288, mika#1419)." --no-verify > "$RESCUE_COMMIT_ERR" 2>&1; then
                # Retry succeeded after cargo fmt
                rm -f "$RESCUE_COMMIT_ERR"

                # mika#2151: same recording as the direct path above — the
                # cargo-fmt retry produces exactly the same class of commit.
                _record_rescue_commit

                POST_RUN_HEAD=$(git -C "$WORKTREE_DIR" rev-parse HEAD 2>/dev/null || true)

                RESULT="$(_compose_rescue_note "$RESCUED_FILES" " + mika#1296")

${RESULT}"

                case "$SKILL" in dev-pilot) RESCUED_DIRTY_WORKTREE=1 ;; esac
            else
                # Retry also failed — abort rescue, leave dirty.
                # Surface the full diagnostic chain: cargo fmt output + retry commit
                # hook output, so the operator can diagnose from the message alone
                # (mika#1296 acceptance criteria).
                RESCUE_ERR_CONTENT=$(cat "$RESCUE_COMMIT_ERR" 2>/dev/null | head -50)
                # mika#1310: if captured output is empty, dump git
                # diagnostic state as fallback so PIPELINE FAILURE
                # carries SOMETHING the operator can act on.
                if [ -z "$(printf '%s' "$RESCUE_ERR_CONTENT" | tr -d '[:space:]')" ]; then
                    RESCUE_ERR_CONTENT="<rescue capture was empty — likely no hook output, falling back to git diagnostic>
git status:
$(git -C "$WORKTREE_DIR" status --short 2>&1 | head -10)
git diff --cached --name-only:
$(git -C "$WORKTREE_DIR" diff --cached --name-only 2>&1 | head -10)"
                fi
                RESULT="PIPELINE FAILURE: auto-rescue commit rejected by pre-commit hook after cargo-fmt retry.
cargo fmt stderr: ${CARGO_FMT_ERR:-<empty>}
Hook output: ${RESCUE_ERR_CONTENT}
Worktree left dirty for operator inspection: ${WORKTREE_DIR}
Still uncommitted there (nothing else holds a copy):
${RESCUED_FILES}

${RESULT}"
                # Do NOT set RESCUED_DIRTY_WORKTREE — prevents empty draft PR
                rm -f "$RESCUE_COMMIT_ERR"
            fi
        else
            # Unknown hook failure — abort rescue, leave dirty
            RESCUE_ERR_CONTENT=$(cat "$RESCUE_COMMIT_ERR" 2>/dev/null | head -50)
            # mika#1310: if captured output is empty, dump git
            # diagnostic state as fallback so PIPELINE FAILURE
            # carries SOMETHING the operator can act on.
            if [ -z "$(printf '%s' "$RESCUE_ERR_CONTENT" | tr -d '[:space:]')" ]; then
                RESCUE_ERR_CONTENT="<rescue capture was empty — likely no hook output, falling back to git diagnostic>
git status:
$(git -C "$WORKTREE_DIR" status --short 2>&1 | head -10)
git diff --cached --name-only:
$(git -C "$WORKTREE_DIR" diff --cached --name-only 2>&1 | head -10)"
            fi
            RESULT="PIPELINE FAILURE: auto-rescue commit rejected by pre-commit hook (non-rustfmt).
Hook output: ${RESCUE_ERR_CONTENT}
Worktree left dirty for operator inspection: ${WORKTREE_DIR}
Still uncommitted there (nothing else holds a copy):
${RESCUED_FILES}

${RESULT}"
            # Do NOT set RESCUED_DIRTY_WORKTREE — prevents empty draft PR
            rm -f "$RESCUE_COMMIT_ERR"
        fi
    fi
}

# _pilot_had_no_shipping_tail — true when this dispatch launched a pilot whose
# PERIMETER did not include opening a PR, AND whose session concluded.
#
# mika#2492. Two axes, and the crossing is the whole point. The autonomous loop
# dispatches every groomed ticket under `/ce-work <plan>` (the mika#1074
# override in `_detect_plan_on_branch`), and `/ce-work` is, in its own words,
# "implementation and local verification only, without the shipping tail". Such
# a pilot never opens a PR — that is its scope, not a truncation. Until this
# ticket the nominal path was therefore classified as a wreck
# (`commit-pushed-no-pr`), which armed three independent guards against the very
# PR the loop exists to produce.
#
# The stamp is written by its PRODUCER (see the two `PILOT_SHIPPING_TAIL=` sites
# in `dispatch_claude_pilot` / `_detect_plan_on_branch`), never reconstructed
# here — same motif as `origin:loop` (mika#2026), `closing_pr_closed_unmerged`
# (mika#2242) and `qa_review_pr_target` (mika#2368).
#
# The `STATUS = success` term is the SECOND axis: a session killed by a
# guardrail or an SDK limit carries `STATUS = terminated` (see the branch at
# `_run_claude_pilot`'s terminated guard and `_halt_family`'s
# `error_max_turns`), never `success`. Truncated work must not be presented as
# complete just because its perimeter had no shipping tail. This is the same
# term the mika#940 Unit 1 guard below already uses, read at the same place.
#
# Fail-safe (mika#2492 R4): every indeterminacy returns false, which falls back
# to the pre-ticket behaviour. An unreadable signal is never a satisfied term.
_pilot_had_no_shipping_tail() {
    [ "${SKILL:-}" = "dev-pilot" ]            || return 1
    [ "${PILOT_SHIPPING_TAIL:-}" = "absent" ] || return 1
    [ "${STATUS:-}" = "success" ]             || return 1
    return 0
}

# ---------------------------------------------------------------------------
# mika#3142 — a halt the pilot DECLARED, read from the session log's tail
# ---------------------------------------------------------------------------
#
# When the per-flight line budget of mika#2693 is exceeded, the pilot stops on
# purpose: no commit, no push, no PR, and a last message of the form
# «**HALTE borne : N lignes … pour `M`**». Nothing in this file could see that.
# `_run_claude_pilot` reads exactly eight fields out of claude-pilot's JSON
# (6691-6722) and NOT ONE of them carries the pilot's last message — that is the
# root. The observable signature of a clean turn with no shipping tail is then
# exactly what `_pilot_had_no_shipping_tail` above recognises, i.e. the
# `no-shipping-tail` class of mika#2492, the NOMINAL path of the autonomous loop
# under the lean tails of mika#2694. So the rescue pushed the branch and opened
# a draft on work the pilot had deliberately not finished: measured on #3081,
# #3092, #3100, #3108. On #3081 the draft even carried
# `rescue-pipeline-verified: yes`, after which `auto_resume_wip_rescue_drafts`
# (mika#1852) un-drafted it — halted work went to review with no decision.
#
# WHERE THE DECLARATION LIVES, and the one reason it is cheap to read: only in
# the session log, already addressed by the global `_SESSION_LOG_PATH` posed at
# 6678 inside `_run_claude_pilot`, which `dispatch_claude_pilot` calls WITHOUT a
# subshell (14633). No `gh` call, no network round-trip, no re-derivation.
#
# WHY A BARE `grep "HALTE borne"` WOULD BE A GUARANTEED FALSE POSITIVE. The rule
# is QUOTED in the plan injected into the pilot's prompt, so it sits near the
# HEAD of every session log — `grep -rn "HALTE borne"` over `skills/`, `.claude/`
# and `docs/` finds the string in `docs/plans/*.md` and nowhere else, eighteen
# plan files each writing the rule. Measured on the two logs of mika#3119
# § Défaut B:
#
#   log          rule quoted at   declared at              lines after   size
#   4492a670-…   l. 100           l. 9630 (`379 lignes`)   24            9 654
#   5813f896-…   l.  88           l. 7268 (`455 lignes`)   26            7 294
#
# Hence TWO independent anchors, and neither one alone would do:
#   * DIGITS right after `HALTE borne :` — the eighteen quotations write the
#     literal `N` at that spot, never a number;
#   * a TAIL WINDOW — because a plan *may* quote the rule with a real number in
#     place of `N`, and the quotations live 88-100 lines from the head while the
#     declarations live 24-26 lines from EOF.
# `tests/test_pilot_halt_declared.sh` attests each anchor in isolation (V3, V4).
#
# DIRECTION OF THE FAIL-SAFE, and it is NOT symmetric. A predicate true by
# mistake would WITHHOLD an artefact — at flight 2b a push and a draft — which is
# precisely the loss mika#1282 exists to prevent, and this file's doctrine on a
# refusal that TAKES SOMETHING AWAY is already written (mika#3038 refuses
# nothing on `_tree_rc=2`; `_pilot_had_no_shipping_tail` answers false on any
# indeterminacy). So every indeterminacy here answers "no halt": variable unset,
# file absent, empty, unreadable, `tail` failing.
#
# A here-string and NOT a pipe — a measured fix, not a preference (mika#2055).
# `grep -q` exits at the first match and closes the pipe; a producer still
# writing takes SIGPIPE and exits 141, and under the `pipefail` this library is
# sourced into that 141 becomes the pipeline's status — the predicate would
# answer "no halt" for a log that carries one. `scripts/verify-no-sigpipe-grep.sh`
# would NOT catch it: its producer vocabulary is `printf|echo` only, so a
# `tail | grep -q` passes under the lint while carrying the regression. And on a
# 120-line window, exceeding the 64 KiB pipe buffer depends on line length, so
# the false negative would be INTERMITTENT. Case V8 of the suite exists for that
# and for nothing else.
#
# ITS ONE CONSUMER IS THE FIRST OF THE THREE STRUCTURAL REFUSALS OF THE Unit 2
# RESCUE BLOCK (15018), which consults it and clears `_recovery_pr_due`: on a
# declared halt the draft PR is withheld and the callback carries
# `NO_PR: pilot_halt_declared`.
#
# `_push_branch` does NOT consult it, and never will — by the decision rendered
# 2026-11-25 (ticket body), not by a deferral. Withholding the push would leave
# the halted work local to a worktree the next dispatch force-removes, and a
# halt is a pause on the work, not a rejection of it; a pushed branch nobody
# claims is a cost the decision accepts by name. Case W8 of the suite asserts
# both halves at once, so adding that guard without rewriting the refusal's
# prose — which promises a pushed branch — goes red.

# The tail window, in lines. 120 is five times the largest measured distance
# (26 lines on `5813f896-…`) and well below the 88 lines of the lowest measured
# head quotation. Recalibration note: the distance is bounded by the length of
# the shipping tail, never by the size of the log.
_PILOT_HALT_TAIL_WINDOW=120
# Deliberately SHORT, and tolerant of the Markdown emphasis on either side: the
# words, free spacing, the colon, free spacing, then a digit. A form it does not
# match answers "no halt", which is the safe direction.
_PILOT_HALT_DECL_RE='HALTE borne[[:space:]]*:[[:space:]]*[0-9]'

# _pilot_declared_halt — true when the pilot's last word was a declared halt.
#
# Structural model: `_pilot_had_no_shipping_tail` above — a conjunction of
# guards that `return 1`, a final `return 0`, nothing else. The `--` before the
# path and before the pattern keeps a leading `-` from becoming an option.
_pilot_declared_halt() {
    local _tail
    [ -n "${_SESSION_LOG_PATH:-}" ]                                   || return 1
    [ -s "$_SESSION_LOG_PATH" ]                                       || return 1
    _tail=$(tail -n "$_PILOT_HALT_TAIL_WINDOW" -- "$_SESSION_LOG_PATH" 2>/dev/null) \
                                                                      || return 1
    [ -n "$_tail" ]                                                   || return 1
    grep -qE -- "$_PILOT_HALT_DECL_RE" <<<"$_tail"                    || return 1
    return 0
}

# ---------------------------------------------------------------------------
# mika#2493 — reading a policy deny: its LETHALITY and its full EVENT.
#
# Two functions, two questions, deliberately separate. The verb "halted" belongs
# to a deny that ENDED the session; a deny the session survived is a note. Until
# this ticket both were labelled identically, and that label made an operator
# AND the orchestrator conclude "failure" on two sessions that had succeeded
# (mika#2493 M0: sessions 98b60020 and a0886164, seven denies between them,
# ZERO terminal).
# ---------------------------------------------------------------------------

# Line cap for the deny-event excerpt below. Bounded because a stderr written
# before cpp#151 carries no lethality marker ANYWHERE, so a scan that only
# stopped on the marker would run to end-of-file.
_POLICY_DENY_EXCERPT_MAX_LINES=12

# _policy_deny_excerpt — read ANSI-stripped stderr on stdin, print ONE
# `[policy:deny]` event in full rather than its first line only (mika#2493 U3):
# the first event that carries `(terminal)` when the stream has one, the first
# event of the stream otherwise (mika#3040).
#
# WHY the terminal one and not the first. The caller writes "The deny's
# lethality marker says (terminal): it ended the session" and then interpolates
# this excerpt under the words `Halt event:`. Lethality is read from the WHOLE
# file (`_policy_deny_lethality`), so on a session carrying several denies the
# two readings answer about different objects and the sentence names an event
# that did not end anything. Measured (mika#3040) over the 3162 `.stderr` of
# `/var/log/claude-pilot` (2026-05-15 → 2026-11-03): 118 sessions carry a
# terminal deny EVENT, and in 98 of them the terminal one is not the first.
# The origin case is groom `e71ada95` (mika#3030), whose `result` cited a
# `cause=default-deny (non-terminal)` refusal under `Halt event:` while the
# `[bash-grep] (terminal)` one six minutes later was what actually ended it.
#
# WHY no parameter. "An event carries `(terminal)`" IMPLIES
# `_policy_deny_lethality` returns `terminal`, since that function greps the
# same file — so selecting the terminal event unconditionally always agrees
# with the announced lethality. The converse is false and its case is named:
# lethality can read `terminal` from the pilot's own PROSE (the mika#2050
# Signal-S cost named above `_policy_deny_lethality`) with no event carrying the
# marker. There this function falls back to the first event — today's behaviour,
# unchanged. Passing the lethality in would add no information the stream does
# not already carry.
#
# FIRST terminal, not last: a terminal deny ENDS its session (mika#2493 M4,
# verified on `da4aa7ae`), so the two coincide on the real population, and only
# "the first" survives a truncated file.
#
# COST, named: the discrimination is a literal substring over the whole event,
# so a refused command whose own text contains `(terminal)` would promote its
# event. Same exposure class, and the same bound, as the whole-file scan of
# `_policy_deny_lethality`.
#
# WHY this is not a one-line grep. The rendered deny is
#   `[policy:deny] <Tool>: <detail>[ [rule-id]] (terminal|non-terminal)`
# and `<detail>` is multi-line whenever the refused command is. The lethality
# marker (cpp#151) FOLLOWS the `[rule-id]` at the END of `<detail>`, so on a
# multi-line deny a `grep -m1` capture loses BOTH. Measured (mika#2493 M2):
# 62 of the 268 stderr files carrying a deny since cpp#151 — 23 %, and the
# ticket's own proof `98b60020` is among them — lose their marker to that
# capture. The message this excerpt lands in tells the operator to "read the
# halt event's bracketed [rule-id] FIRST"; on those 62 that instruction was
# structurally inexecutable. Same doctrine point 3 as mika#2312: never truncate
# the command when reporting it.
#
# Three stop conditions, all three needed (mika#2493 D6): the lethality marker
# (inclusive — it is the end of the event), a line that visibly OPENS another
# log event (leading `[`, the shape of `[init]` / `[debug]` / `[2026-…]`), and
# the line cap. Without the cap a pre-cpp#151 file runs to EOF; without the
# other-event stop a one-line deny followed by `[debug]` noise drags that noise
# to the cap.
#
# Continuation lines are printed INDENTED. Two reasons: the caller interpolates
# the first line right after `Halt event: `, so leaving it flush keeps that
# shape byte-identical; and indenting neutralises the two line-ANCHORED
# reclassification tokens (`^STATUS=CANCELLED`, `^Outcome: PIPELINE_INCOMPLETE`)
# that a continuation line could otherwise open (mika#2493 D5).
# COST, named: the three UNANCHORED tokens are not neutralised. A refused
# command whose text literally contains `PIPELINE FAILURE:` would still
# reclassify the session. That exposure is pre-existing (the current site
# already interpolates the raw deny line) and scrubbing the evidence would
# contradict the non-truncation doctrine this function exists to honour.
#
# Reads stdin, so the one `sed`-based ANSI strip stays visible at its single
# reading site (`_policy_deny_read`). Never short-circuits its input: the awk
# program prints only in `END`, so it reads the whole stream BY CONSTRUCTION and
# the upstream `sed` can never take SIGPIPE and be promoted to the pipeline's
# status under `pipefail` (mika#2055 class). That property used to be a
# deliberate drain after printing; it is now a consequence of the shape — a
# future "simplification" that reintroduced an `exit` on the terminal match
# would break it, which is why it is written down here.
_policy_deny_excerpt() {
    # Two candidates, one pass: `fallback` is the first event of the stream,
    # `term` the first that carries the marker. `close_event` is the only place
    # either is recorded, so the two bookkeepings cannot drift apart.
    awk -v max="${_POLICY_DENY_EXCERPT_MAX_LINES:-12}" '
        function close_event() {
            if (n == 0) return
            if (fallback == "") fallback = buf
            # Literal substring, never a word regex: `(non-terminal)` does NOT
            # contain `(terminal)` — the opening parenthesis the latter needs is
            # occupied by the `-`. Inverting this would reclassify the 1093
            # measured non-terminal denies in one go (mika#2493 T6).
            if (term == "" && index(buf, "(terminal)") > 0) term = buf
            n = 0
            buf = ""
        }
        function open_event(line) {
            buf = line
            n = 1
            if (line ~ /\((non-)?terminal\)/) close_event()
        }
        n > 0 {
            if ($0 ~ /^[[:space:]]*\[/) {
                close_event()
                if (index($0, "[policy:deny]") > 0) open_event($0)
                next
            }
            n++
            buf = buf "\n    " $0
            if ($0 ~ /\((non-)?terminal\)/ || n >= max) close_event()
            next
        }
        index($0, "[policy:deny]") > 0 { open_event($0) }
        END {
            close_event()
            if (term != "") print term
            else if (fallback != "") print fallback
        }
    '
}

# _policy_deny_lethality <stderr_path> — print exactly one of
# `terminal` | `non-terminal` | `undeclared` (mika#2493 U2, D2).
#
# The predicate is on the FILE, never on a captured line. Three measured
# reasons: the marker sits outside the first line in 23 % of cases (M2); a
# single session carries several denies (five for `a0886164`), so the useful
# question is "does a terminal one exist?" rather than "was the first one?";
# and a terminal deny ENDS its session (M4, verified on `da4aa7ae`: sole deny,
# terminal, line 160 of 166), which makes "at least one terminal" and "the last
# one is terminal" coincide while only the former survives truncation.
#
# The discrimination is a literal substring test, and it is safe in the one
# direction that matters: `(non-terminal)` does NOT contain `(terminal)` — the
# opening parenthesis the latter requires is occupied by the `-`. Getting that
# backwards would reclassify the 1093 measured non-terminal denies in one go,
# which is what the negative-control test exists to catch.
#
# `undeclared` asserts NOTHING, and that is the only safe reading (D3). The
# marker does not exist before cpp#151 (2026-09-04), so on that population no
# lethality can be read: folding it onto `non-terminal` would state the false
# thing in the other direction, folding it onto `terminal` would reproduce the
# very defect being repaired. Same house motif as `unknown_provider`
# (mika#2328) and `pilot_stall_signal_unavailable` (mika#2277) — an unreadable
# signal is NAMED, never folded onto a readable value.
#
# Fail-open: absent, unreadable, or empty file → `undeclared`.
#
# COST, named: the scan is on the whole file, so a session whose pilot PROSE
# contains the literal `(terminal)` reads as terminal. That is the mika#2050
# Signal-S class (the pilot's own prose shares the file). It is bounded by the
# U1 guard: the branch this feeds is only reached when NO deliverable was
# produced, so the worst case is a session that produced nothing being called
# `halted (terminal)` instead of carrying a non-terminal note.
_policy_deny_lethality() {
    local _stderr_path="${1:-}"
    local _stripped=""

    if [ -n "$_stderr_path" ] && [ -f "$_stderr_path" ] && [ -r "$_stderr_path" ]; then
        _stripped=$(sed 's/\x1b\[[0-9;]*[mK]//g' "$_stderr_path" 2>/dev/null) || _stripped=""
    fi

    if [ -z "$_stripped" ]; then
        printf '%s' 'undeclared'
        return 0
    fi

    if grep -qF -- '(terminal)' <<<"$_stripped"; then
        printf '%s' 'terminal'
    elif grep -qF -- '(non-terminal)' <<<"$_stripped"; then
        printf '%s' 'non-terminal'
    else
        printf '%s' 'undeclared'
    fi
}

# _policy_deny_read <stderr_path> — the SINGLE site that turns one stderr file
# into the pair (`POLICY_DENY`, `POLICY_DENY_LETHALITY`) (mika#3040 G2).
#
# WHY one function and not two calls at each site. The two sites (dev-pilot's
# HEAD-unchanged branch and dev-groom's drift branch) each asked the two
# questions separately, in near-literal copies of one another. That duplication
# was the material condition for the two readings to drift apart, and they did:
# the sentence "the marker says (terminal): it ended the session" was printed
# next to an event that ended nothing, in 98 of the 118 measured sessions
# carrying a terminal deny. One reading, one pair of values, one place to fix.
#
# IT PUBLISHES, IT DOES NOT PRINT. Two values come out of one reading and one of
# them is free multi-line text, so a stdout return would need a separator in a
# stream that cannot guarantee its absence. Same motif as `_resolve_halt_subtype`
# and its `_HALT_SUBTYPE_RESOLVED`. Neither site declares `local POLICY_DENY`,
# so the assignment reaches the same variable as before and `_rescue_cause_token`
# reads it unchanged.
#
# THE ANSI STRIP LIVES HERE NOW, and that REVERSES a mika#2493 instruction
# written twice in this file ("the ANSI strip stays here, at the site"). The
# intent of that note was that the normalisation be VISIBLE, not that it be
# DUPLICATED — and duplicated is exactly what let the two sites diverge. A
# single site for a `sed` that normalises is still a visible site. Said
# explicitly so the next reader of dispatch-lib does not find a mika#2493
# instruction broken without knowing it was broken knowingly.
#
# Fail-open, identical to the two sites it replaces: an absent, unreadable or
# empty file leaves `POLICY_DENY` empty and the lethality `undeclared` (T7), and
# the halt branches fall through to their generic diagnosis. The two defaults
# are set BEFORE any reading, so no early return can leave them unset.
#
# Writes: POLICY_DENY, POLICY_DENY_LETHALITY (caller-scoped globals).
_policy_deny_read() {
    local _stderr_path="${1:-}"

    POLICY_DENY=""
    POLICY_DENY_LETHALITY="undeclared"

    # `if`, not an `&&` chain — a non-zero `&&` chain is what `set -e` kills.
    if [ -z "$_stderr_path" ] || [ ! -f "$_stderr_path" ] || [ ! -r "$_stderr_path" ]; then
        return 0
    fi

    # mika#2312: the line shape is
    #   `[policy:deny] <Tool>: <detail>[ [rule-id]] (terminal|non-terminal)`
    # and the lethality marker (cpp#151) FOLLOWS the rule-id tag, so the rule-id
    # is the last *bracketed* token, not the last token. An absent tag means
    # `rule_id=None` — the policy default deny (no rule matched), NOT a
    # non-deterministic refusal.
    # mika#2493 (U3): the whole EVENT, not just its first line — `<detail>` is
    # multi-line whenever the refused command is, and both the rule-id and the
    # marker sit at its END.
    POLICY_DENY=$(sed 's/\x1b\[[0-9;]*[mK]//g' "$_stderr_path" 2>/dev/null \
        | _policy_deny_excerpt || true)
    POLICY_DENY_LETHALITY=$(_policy_deny_lethality "$_stderr_path")
}

# Sentinel the note below is keyed on. Both POLICY_DENY sites can fire on one
# dev-groom dispatch (HEAD unchanged AND the plan-validation chain), so without
# an idempotence key the same note would be annexed twice.
_POLICY_DENY_NOTE_SENTINEL="Note: a policy deny was observed and the session continued past it"

# _annex_policy_deny_note <lethality> <excerpt> — append the factual note for a
# deny that did NOT end the session (mika#2493 U2 step 4, D4).
#
# The asymmetry is the conceptual core. A TERMINAL deny *is* the cause, so it
# replaces the branch's diagnosis, as today. A NON-TERMINAL one is not: the
# session ran on after it. Replacing a true diagnosis ("no plan found, likely
# (a) drift (b) a discovery bug") with "halted by policy deny" MOVES the
# ticket's lie instead of closing it — it substitutes a false cause for a real
# one under cover of precision. So the branch that applies keeps the floor and
# the deny is reported in ANNEX, because it may well have hindered the pilot
# without killing it.
#
# Corollary, accepted and deliberate: the note is also written on a SUCCESSFUL
# session. That is exactly what the ticket asks for — a survived non-terminal
# deny is a note. It is short, factual and non-alarming.
#
# HARD constraint (D5): the note must carry none of the reclassification tokens
# `dispatch-lib.sh` itself greps for (`PIPELINE FAILURE:`,
# `STRUCTURAL VIOLATION:`, `HANDLER CRASH`, `^STATUS=CANCELLED`,
# `^Outcome: PIPELINE_INCOMPLETE`). An informational note that introduced one
# would reclassify the session as a failure — the repaired defect, rebuilt by
# its own fix. Held by a test on the PRODUCED TEXT, not by review.
_annex_policy_deny_note() {
    local _lethality="${1:-}" _excerpt="${2:-}" _reading=""

    [ "$_lethality" = "non-terminal" ] || [ "$_lethality" = "undeclared" ] || return 0
    # `if`, not `&& return` — a non-zero `&&` chain is what `set -e` kills.
    if grep -qF -- "$_POLICY_DENY_NOTE_SENTINEL" <<<"${RESULT:-}"; then
        return 0
    fi

    # NOTE ON WORDING: this text must contain neither the reclassification tokens
    # of D5 nor the word the terminal branch owns. A note that said "not halted"
    # would still put that word in a `result` an operator greps, which is the
    # confusion being repaired — and the mika#2493 verification contract asserts
    # its absence on this population.
    if [ "$_lethality" = "non-terminal" ]; then
        _reading="Lethality marker: (non-terminal) — claude-pilot states this refusal did not end the session."
    else
        # D3: say WHY nothing is asserted, and say that the missing half is the
        # pilot build's declaration, not this dispatch's reading.
        _reading="Lethality marker: undeclared — this session's stderr carries no lethality marker at all, in either of the two forms claude-pilot emits, so its lethality cannot be read. The marker exists from cpp#151 onwards (2026-09-04); an older build declares nothing. Neither reading is asserted."
    fi

    RESULT="${RESULT}

${_POLICY_DENY_NOTE_SENTINEL} (mika#2493). It is reported for completeness, not as a cause — the diagnosis above stands on its own. A refusal can hinder a pilot without ending its session, and this one did not end it.
${_reading}

Observed deny: ${_excerpt}"
}

_post_flight_recovery() {
    # Post-flight recovery (mika#1615): extracted from the if [ -n "$STATUS" ]
    # branch so recovery fires on ALL exit paths — structured JSON output,
    # non-structured exit 0, and non-zero exit. Guards within each block use
    # PRE_RUN_HEAD, POST_RUN_HEAD, SKILL, REPO, BRANCH, WORKTREE_DIR — none
    # depend on STATUS. The mika#940 check explicitly checks STATUS=success
    # and naturally short-circuits when STATUS is empty.
    #
    # Variables read/written: PRE_RUN_HEAD, POST_RUN_HEAD, WORKTREE_DIR, SKILL,
    # REPO, BRANCH, ISSUE_NUM, SESSION_ID, LOG_ID, RESULT, STATUS,
    # RESCUED_DIRTY_WORKTREE, PR_URL, VALID_PLAN (all global/caller-scoped).

    # mika#1772: resolve THIS issue's plan once, up front. Both the re-dispatch
    # note below and the plan validation further down need the same answer, and
    # the note used to ask a different question — a glob for any *-plan.md at
    # all, which main satisfies 769 times over, so the note always fired.
    VALID_PLAN=""
    if [ "$SKILL" = "dev-groom" ] && [ -n "$WORKTREE_DIR" ] && [ -d "$WORKTREE_DIR" ]; then
        # mika#2038: stderr is NOT redirected. The three `find` calls inside
        # _find_issue_plan already redirect their own stderr, so before mika#2038
        # the function wrote nothing there and the outer `2>/dev/null` covered no
        # real noise — it only stood ready to swallow the tier-1 selection log
        # that mika#2038 added. The `|| VALID_PLAN=""` fallback is unchanged: a
        # non-zero return still yields an empty string for the recovery logic below.
        #
        # mika#3188: called in THIS shell, not in a `$( )`. The answer comes
        # back through `FIND_ISSUE_PLAN_PATH` because the two ledgers this site
        # annexes — `FIND_ISSUE_PLAN_REFUTED` and `FIND_ISSUE_PLAN_INHERITED` —
        # cannot cross a subshell boundary, which is why `PLAN_REFUTED_NOTE` has
        # been inert here since mika#2038. Only stdout is dropped: stderr still
        # flows, exactly as mika#2038 intends. A non-zero return leaves the
        # global at its entry value, so `VALID_PLAN` is still "" on failure.
        _find_issue_plan >/dev/null || true
        VALID_PLAN="${FIND_ISSUE_PLAN_PATH:-}"
        # mika#2038: a plan can now be found AND deliberately discarded, so the
        # failure text below must not tell the operator that nothing matched and
        # send them hunting a discovery bug or pilot drift. The most likely real
        # cause of a refusal is a plan whose header names the wrong ticket —
        # a milestone parent instead of the sub-issue, say — and that is fixed
        # in the header, not by widening discovery.
        if [ -n "${FIND_ISSUE_PLAN_REFUTED:-}" ]; then
            PLAN_REFUTED_NOTE=". NOTE: a plan file DID match and was deliberately discarded because its header names a different issue: ${FIND_ISSUE_PLAN_REFUTED}. If one of those is the right plan, correct its ticket header rather than the discovery logic"
        else
            PLAN_REFUTED_NOTE=""
        fi
        # mika#3188: the second half of the same duty. Without this note the
        # three failure strings below would say "no filename match" about a
        # worktree that visibly holds a matching file, and the operator would
        # go looking for a discovery bug instead of reading "this groom
        # produced nothing". It also makes every occurrence of the idempotent
        # re-groom case countable after merge: the discarded file is named.
        if [ -n "${FIND_ISSUE_PLAN_INHERITED:-}" ]; then
            PLAN_INHERITED_NOTE=". NOTE: a plan file DID match and was deliberately discarded because it is identical to its version on origin/main, so it is not the product of this groom: ${FIND_ISSUE_PLAN_INHERITED}. On a multi-slice ticket that is the plan of an already-merged slice (mika#3188); this groom wrote nothing, so there is nothing to certify — read the halt reason above rather than the discovery logic"
        else
            PLAN_INHERITED_NOTE=""
        fi
    fi

    # Post-flight diff check: detect zero-commit "success" in repo#number mode.
    if [ -n "$PRE_RUN_HEAD" ] && [ -n "$REPO" ]; then
        if [ -n "$POST_RUN_HEAD" ] && [ "$PRE_RUN_HEAD" = "$POST_RUN_HEAD" ]; then
            # Policy-deny pre-check (Class C disambiguation, extended to dev-pilot
            # from dev-groom — companion to mika#1534). If the pilot halted on a
            # tier1/policy deny mid-flight, "Zero new commits" is the SYMPTOM, not
            # the cause. Read persistent stderr for [policy:deny] before declaring
            # the generic HEAD-unchanged failure. Fail-open: missing stderr → empty
            # POLICY_DENY → fall through to existing messages.
            #
            # See: docs/solutions/workflow-issues/
            #      2026-06-14-dev-groom-drift-misdiagnosis-policy-deny-halt.md
            # mika#3040 (G2): ONE call for the two values. The site builds the
            # path — it knows which file is its own — and `_policy_deny_read`
            # knows how to read it: ANSI strip, `-f`/`-r` fail-open guard, the
            # excerpt and the lethality, from a single reading that cannot
            # disagree with itself.
            _pilot_log_dir; PERSISTENT_STDERR_PATH="$_PILOT_LOG_DIR/${LOG_ID}.stderr"
            _policy_deny_read "$PERSISTENT_STDERR_PATH"

            # mika#1333 Unit 2: For dev-groom re-dispatch, HEAD-unchanged is
            # expected when the plan was already committed in a prior run.
            # The architect pass (_iterate_groom_loop) is what matters — don't
            # poison RESULT with PIPELINE FAILURE for the expected re-dispatch state.
            #
            # mika#2493 (U1): `[ -z "$VALID_PLAN" ]` — a session that DELIVERED
            # cannot be labelled by a deny, whatever its lethality. Measured
            # (M5): the three other branches of this chain already ask "was a
            # plan produced?" before declaring a failure; the deny branch was the
            # only one that did not, and it is the one in front. So this restores
            # a local coherence rather than inventing a predicate. For dev-pilot
            # VALID_PLAN is structurally empty, so the guard is always true and
            # behaviour here is unchanged.
            #
            # THE ORDER OF THE CONJUNCTS IS LOAD-BEARING — do not "normalise" it
            # by putting the guard first. test-dispatch-lib.sh looks for the
            # literal substring `if [ -n "$POLICY_DENY" ]` to measure this
            # branch's position (Test 13, Test 14); leading with the guard would
            # redden two tests nothing asks us to touch, for an identical result.
            if [ -n "$POLICY_DENY" ] && [ -z "$VALID_PLAN" ] && [ "$POLICY_DENY_LETHALITY" = "terminal" ]; then
                # Class C — policy-deny halt. The pilot tried to do legitimate
                # work and was prevented by a tier1/policy allow-list gap. NOT
                # to be confused with LLM drift or genuine dirty-worktree-rescue.
                #
                # mika#2493 (U2): reached only for a deny whose marker says
                # (terminal) — the verb "halted" belongs to a refusal that ended
                # the session. A non-terminal or undeclared deny is annexed as a
                # note after this chain instead.
                RESULT="PIPELINE FAILURE: claude-pilot session halted by policy deny — not generic exit. The deny's lethality marker says (terminal): it ended the session.

Halt event: ${POLICY_DENY}

Read the halt event's bracketed [rule-id] FIRST — it is the last bracketed token, before the trailing (terminal)/(non-terminal) lethality marker. The deny names the refused tool call (a command, or the target path for Write/Edit/Read), never the contents of a file it read. A named [rule-id] is the rule that matched: read that rule. NO [rule-id] means the policy DEFAULT fired — no rule matched the call at all — and there, widening the allow-list to cover the legitimate shape (a) is exactly the remedy, not a dead end. Establish which of the two you have before choosing between (a) and rewriting the dispatch context (b).

Likely a tier1 or tier2 allow-list gap in claude-pilot-py. Investigate the deny rule and either (a) widen the policy to include the legitimate command shape, or (b) rewrite the dispatch context so the pilot avoids the denied command. The pilot was prevented from completing its work — re-dispatching without addressing the substrate gap will hit the same wall.

See: docs/solutions/workflow-issues/2026-06-14-dev-groom-drift-misdiagnosis-policy-deny-halt.md
See: docs/solutions/security-issues/le-classifier-ne-decide-jamais-sur-le-contenu-dun-fichier-2026-09-18.md

${RESULT}"
            elif [ "$SKILL" = "dev-groom" ] && [ -n "$VALID_PLAN" ]; then
                # mika#1772: keyed on a plan for THIS issue, not on any plan file
                # in the worktree. The old glob made this note unconditional for
                # dev-groom, so a first dispatch that wrote nothing was reported
                # as a re-dispatch whose plan had already landed.
                #
                # mika#2031: "already committed" is a claim about git, and
                # VALID_PLAN is an answer from the filesystem — _find_issue_plan
                # walks the worktree, so it finds an UNCOMMITTED plan just as
                # readily. Asserting the commit on that evidence was false in
                # exactly the case the rescue below exists for. Measure it.
                if git -C "$WORKTREE_DIR" ls-files --error-unmatch -- "$VALID_PLAN" >/dev/null 2>&1 \
                   && [ -z "$(git -C "$WORKTREE_DIR" status --porcelain -- "$VALID_PLAN" 2>/dev/null)" ]; then
                    RESULT="Note: HEAD unchanged on dev-groom re-dispatch — the plan for ${REPO}#${ISSUE_NUM} is already committed (${VALID_PLAN}). Architect pass will determine outcome.

${RESULT}"
                else
                    RESULT="Note: HEAD unchanged on dev-groom — the plan for ${REPO}#${ISSUE_NUM} is present in the worktree (${VALID_PLAN}) but NOT committed. dispatch-lib's dirty-worktree rescue preserves it (mika#2031).

${RESULT}"
                fi
            else
                # mika#1772: name the exit code that was actually observed. This
                # branch asserted "exited 0" unconditionally, and the 2026-08-28
                # sessions reached it carrying PILOT_EXIT=1.
                RESULT="PIPELINE FAILURE: claude-pilot exited ${PILOT_EXIT:-unknown} (status ${STATUS:-unknown}) but HEAD unchanged (pre: ${PRE_RUN_HEAD}, post: ${POST_RUN_HEAD}). Zero new commits produced.

${RESULT}"
            fi

            # mika#2493 (U2 step 4, D4): a deny the session survived is annexed
            # AFTER the chain, never in place of it. The branch that applies keeps
            # the floor; the deny is reported because it may have hindered the
            # pilot without killing it. No-op for a terminal deny (already said
            # above) and for no deny at all.
            if [ -n "$POLICY_DENY" ]; then
                _annex_policy_deny_note "$POLICY_DENY_LETHALITY" "$POLICY_DENY"
            fi
        fi

        # Unit 1 (mika#1282): detect dirty worktree on a zero-commit session and
        # preserve its content before anything else runs. Opened to dev-groom by
        # mika#2031; the body lives in _rescue_dirty_worktree() so a test can
        # exercise it directly instead of reimplementing it.
        _rescue_dirty_worktree

        # mika#2348 (T2): normalize Rust the PILOT committed itself. PR #2345's
        # unformatted commit came from no rescue at all, and the lefthook gate
        # that should have caught it is not installed on this machine.
        #
        # ORDER IS LOAD-BEARING, IN BOTH DIRECTIONS. After _rescue_dirty_worktree
        # so a just-rescued commit is in scope; BEFORE the mika#1383 block below,
        # which pushes INLINE (`git push origin "$BRANCH"`, mika#2151) — a
        # normalization placed after it would leave its commit behind the push.
        # Placed here, the dirt it produces is either committed by itself or, if
        # it already committed, absent, and Phase A finds the tree it expects.
        _normalize_committed_rust

        # mika#1383: structural completion gate for HEAD-advanced-no-PR.
        # The pilot session ran content and committed, but ended its turn
        # before invoking `gh pr create` (Mode 1 = bare `/ce-work` launch
        # never had commit→PR in scope; Mode 2 = full `/mika` launch hit
        # prompt-enforcement fragility on the tail). dispatch-lib owns the
        # git/PR tail per mika#1271 (content/workflow split). Honors
        # Vincent's pre-reboot framing: "gate the loop until the tail's
        # fixed". Companion to mika#1282 (handles HEAD-unchanged + dirty);
        # this block handles HEAD-changed + missing PR.
        #
        # What this block does (HEAD changed):
        #   trailing dirty worktree  → Phase A: rescue dirty into wip() commit,
        #                              advance POST_RUN_HEAD.
        #   PR creation              → mika#1679: deferred to the mika#1396
        #                              "commit-pushed-no-pr" rescue in
        #                              dispatch_claude_pilot() (Path B). This gate
        #                              must NOT open its own PR — doing so set the
        #                              global PR_URL and SHADOWED Path B's guard
        #                              (`[ -z "$PR_URL" ]`), opening a non-draft PR
        #                              that bypassed the mika#1613 recovery guards.
        #
        # Scoped to dev-pilot only — dev-groom produces plan-only commits
        # and intentionally has no PR (plan goes on the branch, not in a PR).
        if [ "$SKILL" = "dev-pilot" ] && \
           [ -n "$POST_RUN_HEAD" ] && [ "$PRE_RUN_HEAD" != "$POST_RUN_HEAD" ] && \
           [ -n "$WORKTREE_DIR" ] && [ -n "$BRANCH" ]; then

            # Phase A: rescue any trailing dirty content (pilot committed but
            # left additional uncommitted changes). Same exclusion pattern as
            # mika#1282 (scaffold paths must not be re-committed).
            DIRTY_AFTER_COMMITS=$(git -C "$WORKTREE_DIR" status --porcelain 2>/dev/null | head -5)
            if [ -n "$DIRTY_AFTER_COMMITS" ]; then
                git -C "$WORKTREE_DIR" add -A -- "${RESCUE_EXCLUDE_PATHSPEC[@]}" 2>&9 || true
                if ! git -C "$WORKTREE_DIR" diff --cached --quiet 2>&9; then
                    # mika#2348 (T1): this site staged pilot Rust and committed it
                    # WITHOUT formatting, while its mika#1282 sibling has formatted
                    # since mika#1336 — the comment above says "Same exclusion
                    # pattern as mika#1282", which was true of the pathspec and
                    # false of this. PR #2344's `868e90e4` is the measured cost.
                    _fmt_and_stage_rust
                    # mika#1685: bypass pre-commit hook — see rationale on the
                    # mika#1282 rescue commit above. Same salvage-not-gate principle.
                    if git -C "$WORKTREE_DIR" commit -m "wip(${REPO}#${ISSUE_NUM}): trailing content after pilot end_turn (mika#1383)" --no-verify 2>&9; then
                        # mika#2631: dispatch-lib just committed content the
                        # pilot wrote and never committed — the same fact as the
                        # mika#1282 stamp, on the HEAD-advanced side. Set on the
                        # commit, not on the push: the content is in the branch
                        # either way.
                        RESCUED_TRAILING_CONTENT=1
                        # mika#2151: this is the SECOND push site in dispatch-lib
                        # — it pushes inline, before _push_branch ever runs. A
                        # signal wired only into _push_branch would leave one
                        # rescue class out of two silent, which is why the
                        # recorder and the signal are both wired here too.
                        _record_rescue_commit
                        if git -C "$WORKTREE_DIR" push origin "$BRANCH" 2>&9; then
                            # Signal only after a successful push: until the
                            # commit reaches origin it is in no PR, and
                            # announcing it would name something no operator
                            # can open. A failed push leaves it pending for the
                            # post-_push_branch call site to pick up.
                            _signal_rescue_into_open_pr
                        else
                            echo "rescue_signal.push_deferred: trailing-content rescue not pushed (branch=${BRANCH}) — nothing entered a PR yet; signalling deferred to the post-_push_branch site" >&2
                        fi
                        POST_RUN_HEAD=$(git -C "$WORKTREE_DIR" rev-parse HEAD 2>/dev/null || true)
                        RESULT="${RESULT}

dispatch-lib (mika#1383): rescued trailing dirty content into wip() commit; PR creation deferred to the mika#1396 commit-pushed-no-pr rescue."
                    fi
                fi
            fi

            # mika#1679: PR creation is intentionally NOT done here. The pilot
            # committed + pushed but never reached `gh pr create`; the mika#1396
            # "commit-pushed-no-pr" rescue in dispatch_claude_pilot() (Path B) is
            # the single source of truth for the rescue-PR shape and opens a
            # correct *draft* PR (rescue header + `RECOVERY_PENDING: true` marker
            # + `wip-rescue` label + canonical `PR:` line + a `wip(mika#1383)`
            # marker commit for Guard 2). This gate previously opened its own
            # NON-draft PR, which set the global PR_URL and SHADOWED Path B's
            # `[ -z "$PR_URL" ]` guard — letting a non-draft PR bypass the
            # mika#1613 recovery guards (evidence: mika#PR1678, mika#PR1683).
            # Leaving PR_URL untouched here lets Path B fire correctly. Phase A
            # above still runs so the branch carries the pilot's full work.
        fi
    fi

    # Post-flight plan validation (mika#1033, mika#1032, mika#1394): detect
    # dev-groom drift where the session exits "success" but produced no valid
    # plan file (or only a stub/empty one) and/or never invoked /ce:plan.
    #
    # mika#1394: replaced date-specific `${TODAY_PREFIX}-*-plan.md` with
    # `_find_issue_plan` (issue-number match + content fallback). The old
    # date-prefix pattern false-negatived on re-dispatch when the plan was
    # committed on a prior day, poisoning RESULT with PIPELINE_INCOMPLETE
    # and preventing the GROOMED outcome from reaching mika-dev.
    if [ "$SKILL" = "dev-groom" ] && [ -n "$WORKTREE_DIR" ] && [ -d "$WORKTREE_DIR" ]; then
        # VALID_PLAN was resolved at the top of this function (mika#1772).

        # Check session log for /ce:plan invocation (mika#1032).
        # Broad pattern covers Skill tool call JSON, command strings, etc.
        # Fail-open: if log is unavailable, skip the check with a warning.
        _pilot_log_dir; SESSION_LOG="$_PILOT_LOG_DIR/${LOG_ID}.log"
        CE_PLAN_INVOKED=""
        if [ -f "$SESSION_LOG" ] && [ -r "$SESSION_LOG" ]; then
            if grep -qiE 'ce[.:\-_]plan' "$SESSION_LOG" 2>/dev/null; then
                CE_PLAN_INVOKED="1"
            fi
        else
            echo "Warning: session log not available at $SESSION_LOG — skipping /ce:plan invocation check" >&2
            # Treat as unknown — don't fail on missing log
            CE_PLAN_INVOKED="unknown"
        fi

        # Policy-deny pre-check (drift-misdiagnosis fix, docs/solutions/
        # workflow-issues/2026-06-14-dev-groom-drift-misdiagnosis-policy-deny-halt.md).
        # If the pilot was halted by claude-pilot's tier1/policy classifier
        # on a research bash command, it is NOT LLM drift — the pilot
        # tried to do its work and was prevented. Disambiguate by reading
        # the persistent stderr for [policy:deny] before declaring drift.
        # Fail-open: if stderr is unavailable, fall through to the
        # existing drift messages.
        # mika#3040 (G2): ONE call for the two values, the same one the
        # dev-pilot site makes. This site and that one were near-literal copies,
        # and that is what let the excerpt and the lethality answer about
        # different objects. See `_policy_deny_read` for the reading itself.
        _pilot_log_dir; PERSISTENT_STDERR_PATH="$_PILOT_LOG_DIR/${LOG_ID}.stderr"
        _policy_deny_read "$PERSISTENT_STDERR_PATH"

        # mika#2493 (U1): `[ -z "$VALID_PLAN" ]` — this is the branch that
        # produced the ticket. It tested POLICY_DENY at the head of the chain with
        # NO condition, so a dev-groom that had written its plan, committed it and
        # succeeded was labelled a pipeline failure the moment any refusal sat in
        # its stderr (M0: sessions 98b60020 and a0886164, seven denies, zero
        # terminal, both `status: success`). The correct intent is written three
        # lines above, in the comment this branch has always carried:
        # "Disambiguate by reading the persistent stderr ... BEFORE DECLARING
        # DRIFT" — the deny was meant to disambiguate a failure already
        # established, and was implemented as a priority diagnosis. There is
        # nothing to disambiguate once the session has delivered.
        #
        # THE ORDER OF THE CONJUNCTS IS LOAD-BEARING — do not "normalise" it by
        # putting the guard first. test-dispatch-lib.sh looks for the literal
        # substring `if [ -n "$POLICY_DENY" ]` to measure this branch's position
        # against the drift message (Test 13); leading with the guard would redden
        # a test nothing asks us to touch, for an identical result. What the fix
        # changes is WHEN both conditions apply, never their relative order.
        if [ -n "$POLICY_DENY" ] && [ -z "$VALID_PLAN" ] && [ "$POLICY_DENY_LETHALITY" = "terminal" ]; then
            # Class C — policy-deny-induced early halt. The pilot made a
            # legitimate research request that hit a tier1/policy allow-list
            # gap. This is NOT LLM drift; the operator should investigate
            # the deny rule, not the pilot's reasoning.
            #
            # mika#2493 (U2): reached only for a deny whose marker says
            # (terminal). A non-terminal or undeclared deny is annexed as a note
            # after this chain, so the branch that really applies keeps the floor.
            RESULT="PIPELINE FAILURE: dev-groom session halted by claude-pilot policy deny — not LLM drift. The deny's lethality marker says (terminal): it ended the session.

Halt event: ${POLICY_DENY}

Read the halt event's bracketed [rule-id] FIRST — it is the last bracketed token, before the trailing (terminal)/(non-terminal) lethality marker. The deny names the refused tool call (a command, or the target path for Write/Edit/Read), never the contents of a file it read. A named [rule-id] is the rule that matched: read that rule. NO [rule-id] means the policy DEFAULT fired — no rule matched the call at all — and there, widening the allow-list to cover the legitimate shape (a) is exactly the remedy, not a dead end. Establish which of the two you have before choosing between (a) and rewriting the dispatch context (b).

Likely a tier1 or tier2 allow-list gap in claude-pilot-py. Investigate the deny rule and either (a) widen the policy to include the legitimate research command shape, or (b) rewrite the dispatch context so the pilot avoids the denied command. The pilot was prevented from completing its work — re-grooming this ticket without addressing the substrate gap will hit the same wall.

See: docs/solutions/workflow-issues/2026-06-14-dev-groom-drift-misdiagnosis-policy-deny-halt.md
See: docs/solutions/security-issues/le-classifier-ne-decide-jamais-sur-le-contenu-dun-fichier-2026-09-18.md

${RESULT}"
        elif [ -z "$VALID_PLAN" ] && [ "$CE_PLAN_INVOKED" = "unknown" ]; then
            # mika#1772: the log could not be read, so nothing was detected in it
            # either way. Saying "no /ce:plan invocation detected" here reports a
            # search that never happened — the shape both 2026-08-28 callbacks
            # took, since neither session ever created its .log file.
            RESULT="PIPELINE FAILURE: dev-groom: _find_issue_plan returned empty for $REPO#$ISSUE_NUM (no filename match *-${ISSUE_NUM}-*-plan.md, no anchored header match in first 20 lines, and no broad issue-number reference in first 50 lines)${PLAN_REFUTED_NOTE}${PLAN_INHERITED_NOTE}. The session log was not readable at ${SESSION_LOG}, so whether /ce:plan ran is unknown. Inspect \${WORKTREE_DIR}/docs/plans/*-plan.md >500 bytes directly — if a plan exists, this is a _find_issue_plan discovery bug (see mika#1617 class); if no plan exists, the session produced nothing.

${RESULT}"
        elif [ -z "$VALID_PLAN" ] && [ "$CE_PLAN_INVOKED" != "1" ]; then
            # Both checks failed: no plan file AND /ce:plan never called
            RESULT="PIPELINE FAILURE: dev-groom: _find_issue_plan returned empty for $REPO#$ISSUE_NUM (no filename match *-${ISSUE_NUM}-*-plan.md, no anchored header match in first 20 lines, and no broad issue-number reference in first 50 lines)${PLAN_REFUTED_NOTE}${PLAN_INHERITED_NOTE} and no /ce:plan invocation detected in session log. Likely causes: (a) pilot drifted into executor mode without writing a plan, (b) plan was written but _find_issue_plan's three-tier discovery didn't match — check \${WORKTREE_DIR}/docs/plans/*-plan.md >500 bytes to distinguish (see mika#1617 class).

${RESULT}"
        elif [ -z "$VALID_PLAN" ]; then
            # Plan file missing but /ce:plan was called (or log unavailable)
            RESULT="PIPELINE FAILURE: dev-groom: _find_issue_plan returned empty for $REPO#$ISSUE_NUM (no filename match *-${ISSUE_NUM}-*-plan.md, no anchored header match in first 20 lines, and no broad issue-number reference in first 50 lines)${PLAN_REFUTED_NOTE}${PLAN_INHERITED_NOTE}. Inspect \${WORKTREE_DIR}/docs/plans/*-plan.md >500 bytes directly — if a plan exists, this is a _find_issue_plan discovery bug (see mika#1617 class); if no plan exists, the pilot drifted into executor mode.

${RESULT}"
        elif [ "$CE_PLAN_INVOKED" != "1" ] && [ "$CE_PLAN_INVOKED" != "unknown" ]; then
            # Valid plan file exists but /ce:plan was never invoked.
            # Demoted from PIPELINE FAILURE to advisory note (mika#1303):
            # pilot Write-tool plan creation is a valid path. The plan
            # file's existence + size threshold + downstream architect
            # verdict are the structural contract — the slash-command
            # invocation is one of multiple valid paths to producing a
            # plan, not the gate itself.
            echo "Note: dev-groom produced a plan file ($VALID_PLAN) without explicit /ce:plan invocation. Plan-file existence is the operative gate." >&2
        fi

        # mika#2493 (U2 step 4, D4): annexed AFTER the chain, never in place of
        # it. Corollary accepted deliberately — this also fires on a SUCCESSFUL
        # dev-groom, which is exactly what the ticket asks for: a survived
        # non-terminal deny is a note. No-op for a terminal deny and for no deny.
        if [ -n "$POLICY_DENY" ]; then
            _annex_policy_deny_note "$POLICY_DENY_LETHALITY" "$POLICY_DENY"
        fi
    fi

    # Issue #138: Discover actual PR URL from the branch
    PR_URL=""
    # mika#2121 (U1): this is the main-path emission site. On no PR it now writes
    # `NO_PR: <reason>` — the terminal line for the muted case (dead pilot, no
    # commits, no rescue eligible: the 306-failure shape). When a rescue DOES run
    # later (site 3), _set_pr_status_line strips this line and replaces it, so the
    # delivered callback never carries two PR-status lines.
    if [ -n "$REPO" ] && [ -n "$BRANCH" ]; then
        PR_URL=$(_pr_list_url "$REPO" "$BRANCH")
        if [ -n "$PR_URL" ]; then
            # mika#2026: stamp origin on the artefact itself. Fail-open — a
            # missing marker costs an `unknown` row in the report, never a dispatch.
            _stamp_pr_origin "$REPO" "$PR_URL" loop || true
            _set_pr_status_line "PR: ${PR_URL}"
        else
            _set_pr_status_line "NO_PR: $(_classify_no_pr_reason "$REPO" "$BRANCH" "$_LAST_PR_QUERY_RC")"
        fi
    else
        _set_pr_status_line "NO_PR: $(_classify_no_pr_reason "$REPO" "$BRANCH" 0)"
    fi

    # mika#940 Unit 1: post-flight PR-existence check.
    # Detect dev-pilot success-with-commits-but-no-PR — the premature-EndTurn
    # family where the model emits `[done] Success` after Edit/Compound
    # phases but before reaching git push + gh pr create. Classify as
    # PIPELINE FAILURE so mika-dev surfaces the gap instead of marking the
    # parent task `completed` on a stranded worktree.
    #
    # Guards:
    #   - $STATUS = success: don't double-classify already-failed sessions
    #     (per architect-validated plan; QA-review-#1140 finding 1).
    #   - $SKILL = dev-pilot: dev-groom commits a plan but no PR; the
    #     existing plan-validation check (mika#1134) covers that path.
    #   - $PR_URL empty: PR-discovery above found nothing.
    #   - $PRE_RUN_HEAD != $POST_RUN_HEAD: commits exist. If HEAD unchanged,
    #     the zero-commit check earlier in this block already fires.
    #   - ! _pilot_had_no_shipping_tail (mika#2492): the sentence this block
    #     writes — "Pipeline truncated before git push + gh pr create" — is
    #     FALSE for a pilot whose perimeter never had that step. Without this
    #     term the nominal `/ce-work` path takes a `PIPELINE FAILURE:` and the
    #     Unit 3 cascade below mechanically falls to PIPELINE_INCOMPLETE.
    if [ "$STATUS" = "success" ] && [ "$SKILL" = "dev-pilot" ] && [ -z "$PR_URL" ] && [ -n "$PRE_RUN_HEAD" ] && [ -n "$POST_RUN_HEAD" ] && [ "$PRE_RUN_HEAD" != "$POST_RUN_HEAD" ] && ! _pilot_had_no_shipping_tail; then
        RESULT="PIPELINE FAILURE: claude-pilot produced commits (${PRE_RUN_HEAD}..${POST_RUN_HEAD}) but no PR was opened on branch '${BRANCH}'. Pipeline truncated before git push + gh pr create.

${RESULT}"
    fi

    # mika#940 Unit 3: outcome classification line for operator/mika-dev
    # consumption. Replaces heuristic log inspection with a single
    # structured marker. Order matters: pipeline failure wins over any
    # success-shape outcome.
    if grep -qF -- "PIPELINE FAILURE:" <<<"$RESULT"; then
        RESULT="${RESULT}

Outcome: PIPELINE_INCOMPLETE — manual recovery needed."
    elif [ -n "$PR_URL" ]; then
        RESULT="${RESULT}

Outcome: PR_OPENED — ${PR_URL}"
    elif [ "$SKILL" = "dev-groom" ] && [ -n "${VALID_PLAN:-}" ]; then
        # $VALID_PLAN is set by the dev-groom plan-validation block earlier
        # when a docs/plans/*-plan.md file >500 bytes is found.
        # mika#1333: emit PLAN_COMMITTED (not PLAN_GROOMED) at this stage.
        # The architect pass hasn't run yet — PLAN_GROOMED is only emitted
        # after _iterate_groom_loop succeeds (see dispatch_claude_pilot).
        RESULT="${RESULT}

Outcome: PLAN_COMMITTED — ${VALID_PLAN}"
    elif _pilot_had_no_shipping_tail; then
        # mika#2492. This value is TRANSITORY on the nominal path: Path B, a few
        # hundred lines below in `dispatch_claude_pilot`, opens the draft PR and
        # rewrites this line to `PR_OPENED` via `_set_outcome_line`. Nobody reads
        # `^Outcome: ` in between — the only two readers are
        # `_measure_cycle_output` and `_gate_non_empty_cycle`, reached from
        # `_deliver_callback` (after Path B) and from the EXIT trap.
        #
        # The EXIT trap is the one intermediate reader, and it is exactly why
        # this arm exists rather than falling through to the `UNKNOWN — inspect
        # worktree manually.` default: on the population where dispatch-lib dies
        # between here and Path B, this sentence is TRUE at the instant it is
        # read (no PR was opened, the work waits in the worktree) and it is at
        # least as actionable as the `PIPELINE_INCOMPLETE — manual recovery
        # needed` that population receives today, with a named motive on top.
        RESULT="${RESULT}

Outcome: PIPELINE_INCOMPLETE — no_shipping_tail: dispatch-lib did not reach PR creation."
    else
        RESULT="${RESULT}

Outcome: UNKNOWN — inspect worktree manually."
    fi
}

_check_pilot_force_push() {
    # Post-flight pilot push guard (mika#1318). Detects whether the pilot
    # pushed to the remote during its session — a scope-of-authority violation
    # for dev-groom (content-only; push is dispatch-lib's job). Returns 0 if
    # no violation, 1 if violation detected. Called unconditionally from
    # dispatch_claude_pilot(); skill-scoping is internal (early-return for
    # non-dev-groom skills).
    #
    # LA QUESTION POSÉE, et elle est plus étroite que « le SHA a-t-il changé ? »
    # (mika#3128). Il y avait ici : « if remote state changed between pre-run
    # and post-run, the pilot pushed (any push, not just force-push, is a
    # violation) » — et c'est littéralement la phrase que #3004 a démentie. La
    # question est : la ref distante a-t-elle avancé vers du contenu PRODUIT PAR
    # LE PILOTE ? Une ref qui DISPARAÎT ne produit aucun contenu — après elle il
    # n'existe, nulle part, aucun commit à attribuer à qui que ce soit.
    #
    # Le 2026-11-01, #3004 : le groom démarre sur une branche présente sur
    # `origin` à `8da087abd` ; 66 secondes plus tard, le vol en cours,
    # l'opérateur ferme la draft sans merge et supprime la branche. Dix minutes
    # après, la garde lit `post_remote=<none>`, le terme d'égalité est faux, et
    # le dispatch rend `STRUCTURAL VIOLATION: pilot push detected`. Le coût
    # n'est pas la phrase fausse : au site d'appel, un `rc=1` court-circuite
    # `_iterate_groom_loop` ET `_push_branch` puis délivre le callback — le plan
    # était commité en local et n'a jamais vu l'architecte. Un vol de groom
    # entier perdu sur un geste humain.
    #
    # Haleter ne récupère rien, d'ailleurs, et coûte tout : la ref est déjà
    # partie et aucune garde post-vol ne la ramène. L'arrêt ne protégeait rien.
    #
    # TROIS issues de chaque côté, jamais deux, et elles viennent du CONTRAT du
    # rc de `ls-remote --exit-code` (lu via le lecteur unique
    # `_remote_branch_exists`, mika#2626), pas d'une inférence sur un `stdout`
    # vide :
    #
    #  pré-vol \ post-vol | présente, même SHA | présente, autre SHA | absente         | indéterminée
    #  ------------------ | ------------------ | ------------------- | --------------- | ------------
    #  présente           | propre (0)         | VIOLATION (1)       | SUPPRESSION → 0 | fail-open (0)
    #  absente            | n/a                | VIOLATION (1)       | propre (0)      | fail-open (0)
    #  non mesurée        | fail-open (0)      | fail-open (0)       | fail-open (0)   | fail-open (0)
    #
    # La ligne « non mesurée » est ENTIÈREMENT fail-open, et son terme est
    # évalué AVANT la lecture post-vol : sans pré-vol il n'y a pas de
    # comparaison à faire, donc pas de round-trip réseau à dépenser. C'est la
    # moitié symétrique du même défaut — `PRE_RUN_REMOTE_HEAD` était vide dans
    # DEUX cas, « pas sur le distant » et « l'`ls-remote` n'a pas répondu »,
    # donc un échec réseau d'avant-vol faisait lire « la branche est apparue ⇒
    # violation » à une branche présente depuis le début. Règle maison
    # mika#2277 : un signal qu'on ne peut pas lire n'est jamais un terme
    # satisfait.
    #
    # Ce que ce vol NE touche pas : lire l'AUTEUR de la suppression. Un
    # `ls-remote` n'en porte aucun, et le lire demanderait l'API des événements
    # du dépôt sur le chemin de la boucle — pour une décision déjà prise par la
    # forme du fait. On n'a pas besoin de savoir *qui* a supprimé pour savoir
    # qu'une suppression n'est pas un push.

    # Skill scope: dev-groom only (R5). Dev-pilot's push is legitimate.
    [ "$SKILL" = "dev-groom" ] || return 0

    # Guard: repo#number mode only (worktree must exist).
    [ -n "$WORKTREE_DIR" ] && [ -n "$BRANCH" ] || return 0

    # Terme du pré-vol d'abord — la ligne « non mesurée » de la matrice. Le vide
    # d'un état jamais initialisé (mode texte libre) tombe ici aussi : un état
    # qu'on n'a pas posé n'accuse personne.
    local pre_state="${PRE_RUN_REMOTE_STATE:-}"
    if [ "$pre_state" != "present" ] && [ "$pre_state" != "absent" ]; then
        echo "pilot_push_guard.clean: pre-flight remote state was not measured (state='$pre_state') — fail-open, nothing attributed to the pilot (branch=$BRANCH)" >&2
        return 0
    fi

    # UN SEUL appel pour les deux questions — existence par le rc, SHA par le
    # `REMOTE_BRANCH_SHA` que le lecteur publie. Deux appels ouvriraient une
    # fenêtre TOCTOU entre « existe-t-elle ? » et « à quel SHA ? », sur
    # exactement la race que ce ticket corrige.
    local post_state post_remote_head="" remote_rc=0
    _remote_branch_exists "$WORKTREE_DIR" "$BRANCH" || remote_rc=$?
    case "$remote_rc" in
        0) post_state="present"; post_remote_head="$REMOTE_BRANCH_SHA" ;;
        1) post_state="absent" ;;
        *) post_state="unread" ;;
    esac

    # Fail-open réseau post-vol : un distant qui n'a pas répondu ne bloque pas
    # un dispatch légitime, et `_push_branch` échouera de son côté s'il est
    # vraiment injoignable.
    if [ "$post_state" = "unread" ]; then
        echo "pilot_push_guard.clean: ls-remote failed (network?) — fail-open (branch=$BRANCH)" >&2
        return 0
    fi

    if [ "$post_state" = "absent" ]; then
        if [ "$pre_state" = "present" ]; then
            # LE BRAS DE #3004 : rendre 0, et NOMMER le fait.
            #
            # DEUX surfaces, et la seconde porte seule. Le stderr de cette
            # fonction est le `Stdio::piped()` de `spawn_long_running_exec`, que
            # l'exécuteur ne lit QUE dans `if !status.success()` — sur un
            # dispatch qui réussit le tube est jeté sans être lu (Signal M,
            # mesuré par mika#2050). Un fait qui ne vivrait que là ne serait lu
            # par personne : il va donc dans le `RESULT`, à côté des lignes
            # `Stale-ref:` et `Remote-probe:` que `_push_branch` y écrit pour
            # cette raison précise.
            #
            # Prose, et aucun token machine : les deux lecteurs du `RESULT` sont
            # `grep -qF "PIPELINE FAILURE:"` et `^Outcome: `, et le `RE_NO_PR`
            # de `dispatcher.rs` ne match ni `PR:` ni `NO_PR:` — une ligne de
            # prose ne touche aucun des trois.
            #
            # CE QUE LA LIGNE NE FAIT PAS : juger s'il faut recréer la branche.
            # C'est la décision de `_push_branch`, qui la prend déjà sur
            # `remote_known_absent` + l'arbre (mika#2626, mika#3038). Laisser le
            # vol continuer l'amène donc dans un chemin DÉJÀ CONÇU, pas dans un
            # trou ; dupliquer ce jugement ici créerait les deux prédicats
            # divergents que mika#2626 a passé un ticket entier à réunir.
            echo "pilot_push_guard.branch_deleted: the remote ref for $BRANCH vanished during the pilot session (it was at $PRE_RUN_REMOTE_HEAD at launch) — a deletion produces no content, so nothing is attributed to the pilot (mika#3128)" >&2
            RESULT="${RESULT}
Vanished-ref: origin/$BRANCH was present at $PRE_RUN_REMOTE_HEAD when the pilot launched and the remote no longer carries it — a deletion produces no commit to attribute, so this is NOT counted as a pilot push (mika#3128); the flight continues and _push_branch decides on its own whether anything is left to publish"
            return 0
        fi
        # pré=absente, post=absente : la branche n'a jamais été poussée. Vol
        # nominal d'un premier groom.
        echo "pilot_push_guard.clean: branch $BRANCH absent from the remote before and after the pilot session" >&2
        return 0
    fi

    # post=présente. L'égalité des SHA est le seul terme propre, et elle exige
    # un pré-vol PRÉSENT : `pre=absente` + `post=présente`, c'est le pilote qui
    # a créé la branche, et ça reste une violation.
    if [ "$pre_state" = "present" ] && [ "${PRE_RUN_REMOTE_HEAD:-}" = "$post_remote_head" ]; then
        echo "pilot_push_guard.clean: no remote-ref change during pilot session (branch=$BRANCH)" >&2
        return 0
    fi

    # Violation detected. `post_remote` porte TOUJOURS un SHA ici — ce bras
    # n'est atteignable que sur `post_state=present` — et c'est l'assertion qui
    # dit que le défaut de #3004 est fermé : la chaîne `post_remote=<none>` ne
    # peut plus se former. Le `pre_remote=<none>` du côté GAUCHE, lui, reste :
    # il désigne la branche créée par le pilote, qui est une vraie violation.
    PUSH_VIOLATION_DETECTED=1
    PUSH_VIOLATION_EVIDENCE="pre_remote=${PRE_RUN_REMOTE_HEAD:-<none>} post_remote=${post_remote_head}"
    echo "pilot_push_guard.violation: pilot pushed to remote during session (branch=$BRANCH, $PUSH_VIOLATION_EVIDENCE)" >&2
    return 1
}

# `_remote_branch_exists <repo_dir> <branch>` — le distant porte-t-il cette
# branche, MAINTENANT ? (mika#2626)
#
# Lecteur UNIQUE de ce fait. Deux sites le posaient, par deux prédicats
# différents : `_set_up_worktree` demandait au distant (`ls-remote`) et
# `_push_branch` demandait à la ref de suivi LOCALE (`rev-parse --verify
# origin/$BRANCH`). Le 2026-10-01, dans le MÊME dispatch, les deux ont répondu
# différemment — « absente » pour le worktree, basé sur origin/main, et
# « présente » pour le push, qui en a déduit `diverged`, a posé un
# `--force-with-lease` sur une ref que personne n'avait avancée, et a laissé
# 90,40 USD de travail local-only. C'est le motif que la maison a documenté deux
# fois : mika#2158 (promotion et routage de dispatch répondaient différemment à
# la même question, pendant des mois, sans que rien casse) et mika#2484 (une
# divergence à quatre étapes d'écart dans le même handler).
#
# Une ref de suivi LOCALE ne répond PAS à cette question. `fetch origin
# "$BRANCH"` ne l'élague jamais, et `--prune` n'y change rien — mesuré sur git
# 2.53.0 : git échoue d'abord sur `couldn't find remote ref`, donc le prune
# n'est jamais atteint, et la ref orpheline est encore là après. Seul `fetch
# --prune origin` NU élague, et il est écarté pour trois raisons dont la
# troisième décide : il fetche toutes les branches du dépôt à chaque dispatch ;
# il mute les refs de suivi du common dir, partagé par tous les worktrees du
# checkout, donc il prunerait aussi celles d'autres dispatches en vol ; et il ne
# répond pas à la question posée — `ls-remote` la pose directement, pruner est
# un moyen détourné d'y répondre en modifiant l'état local.
#
# TROIS issues, et la sémantique du rc est CONTRACTUELLE, pas observée par
# accident (`git ls-remote --help` : « Exit with status "2" when no matching
# refs are found in the remote repository. Usually the command exits with status
# "0" to indicate it successfully talked with the remote repository ») :
#
#   rc de ls-remote --exit-code | rend | sens
#   ---------------------------- | ---- | ------------------------------------
#   0                            | 0    | PRÉSENTE
#   2                            | 1    | ABSENTE
#   autre (128, …)               | 2    | INDÉTERMINÉE — le distant n'a pas répondu
#
# L'issue indéterminée est NOMMÉE plutôt que choisie par défaut : l'appelant
# retombe sur le prédicat d'aujourd'hui (la ref de suivi locale). C'est la règle
# maison « un signal qu'on ne peut pas lire n'est jamais un terme satisfait »
# (mika#2277) appliquée dans les DEUX sens — traiter un réseau coupé comme
# « absente » serait affirmer une mesure qu'on n'a pas faite, et pousser en
# first-push sur une branche que le distant porte peut-être. Le coût du repli
# est borné, et il est exactement le comportement courant.
#
# Le répertoire est un ARGUMENT : les appelants n'opèrent pas tous sur le même
# ($SUB_REPO_DIR pour le setup du worktree, $WORKTREE_DIR pour le push, pour la
# capture d'avant-vol et pour la garde post-vol).
#
# LE SHA PASSE PAR ICI AUSSI, depuis mika#3128 — et c'est la réécriture d'un
# « ne pas faire » dont la raison a cessé d'être vraie. Il y avait à cette place
# : « NE PAS unifier avec les deux autres `ls-remote` du fichier
# (`PRE_RUN_REMOTE_HEAD`, `_check_pilot_force_push`) : ils lisent le SHA, pas
# l'existence. Question différente, prédicat différent. » Le 2026-11-01, #3004 a
# démenti la prémisse : la garde de mika#1318 a eu besoin des DEUX faits à la
# fois, parce que distinguer « la ref a avancé » (SHA) de « la ref a disparu »
# (existence) est précisément ce qui lui manquait pour ne pas attribuer au
# pilote une suppression faite par un humain.
#
# Deux appels — celui-ci puis un `ls-remote` pour le SHA — auraient rouvert une
# fenêtre TOCTOU entre « existe-t-elle ? » et « à quel SHA ? », sur exactement
# la race que #3004 a produite. Or un `ls-remote --exit-code` répond aux deux en
# UNE lecture : ce lecteur publie donc le SHA qu'il tenait déjà et jetait. Ce
# n'est pas l'unification que l'ancien commentaire interdisait (deux prédicats
# divergents sur un même fait), c'est son contraire — les deux sites qui
# lisaient le SHA par leur propre `ls-remote` délèguent maintenant ici, et le
# fichier revient à UN lecteur pour les deux faits.
#
# `REMOTE_BRANCH_SHA` n'est valide QUE juste après un appel, et il est remis à
# vide à CHAQUE entrée : un appelant qui le lirait sans avoir appelé lit le
# vide, jamais la mesure du voisin. Les appelants qui ne veulent que le
# prédicat l'ignorent sans rien changer.
#
# Ce qu'il ne faut toujours PAS faire : répondre à cette question par la ref de
# suivi locale (les cellules du haut disent pourquoi), ou poser un second
# `ls-remote --exit-code` ailleurs dans le fichier — le scan V5 de
# `test-dispatch-lib.sh` refuse le second et compte les appelants du premier.
_remote_branch_exists() {
    local repo_dir="$1" branch="$2"
    local rc=0 out=""
    REMOTE_BRANCH_SHA=""
    out=$(git -C "$repo_dir" ls-remote --exit-code origin "refs/heads/$branch" 2>/dev/null) || rc=$?
    case "$rc" in
        0) REMOTE_BRANCH_SHA=$(printf '%s' "$out" | cut -f1); return 0 ;;
        2) return 1 ;;
        *) return 2 ;;
    esac
}

_push_branch() {
    # Canonical push step in dispatch-lib's git workflow (mika#1271 contract
    # refactor; introduced as _post_flight_push in mika#1268). After
    # _run_claude_pilot completes, push any local-ahead commits to origin
    # regardless of pilot exit code. Handles both first-push (no origin/$BRANCH)
    # and existing-remote cases.

    # Guard: repo#number mode only — free-text mode has no branch to push.
    [ -n "$REPO" ] && [ -n "$WORKTREE_DIR" ] && [ -n "$BRANCH" ] || return 0

    # Pre-push duplicate-commit guard (mika#784)
    if ! _check_duplicate_commits; then
        echo "WARN: push_branch skipped — duplicate-commit guard failed for $BRANCH" >&2
        RESULT="${RESULT}
Push: SKIPPED — duplicate-commit guard detected patch-equivalent commits on branch that could not be auto-rebased. Manual resolution required."
        return 1
    fi

    # Fetch fresh remote state. No-ops if origin/$BRANCH doesn't exist (first-push).
    git -C "$WORKTREE_DIR" fetch origin "$BRANCH" 2>/dev/null || true

    # Three git states, distinguished against the REMOTE-TRACKING branch
    # (origin/$BRANCH) — never against local `main` (mika#1407):
    #   (a) HEAD == origin/$BRANCH         → nothing to push. NO-OP, NOT a
    #                                        divergence (early `return 0` below).
    #   (b) HEAD ahead of origin/$BRANCH   → push (fast-forward, or
    #                                        --force-with-lease when ancestry
    #                                        proves the branch was rebased).
    #   (c) branch base behind origin/main → a REBASE concern owned by
    #                                        _set_up_worktree; ORTHOGONAL to the
    #                                        push decision and not consulted here.
    # mika#1407: the dev-groom pilot used to make this call in prose and
    # conflated (c) — a stale local `main` ref — with (b), emitting a spurious
    # "remote divergence detected; abort" on a branch that had nothing to push.
    # The push decision lives here in code, keyed solely on origin/$BRANCH..HEAD,
    # so the stale-main symptom can never drive it.
    #
    # Branch on remote-ref existence (F1 fix from architect review on mika#1268):
    # Determine push mode: first-push, fast-forward, or diverged (mika#1364).
    #
    # mika#2626: l'existence de la branche sur le distant est établie en
    # DEMANDANT AU DISTANT, jamais en lisant la ref de suivi locale. Cette
    # ligne demandait `rev-parse --verify "origin/$BRANCH"`, et une ref orpheline
    # — la branche d'une phase précédente, supprimée par la forge au merge de sa
    # PR, jamais élaguée du checkout partagé — y répondait OUI. Le lease partait
    # alors sur un SHA que le distant ne portait plus, échouait en `stale info`,
    # et le travail restait local. Le lecteur et son raisonnement complet :
    # `_remote_branch_exists` ci-dessus.
    local push_mode="first-push"
    local remote_rc=0
    _remote_branch_exists "$WORKTREE_DIR" "$BRANCH" || remote_rc=$?

    # La ref de suivi locale est lue pour ce qu'elle est : un fait LOCAL, qui
    # sert à nommer l'anomalie et à borner le bloc ci-dessous, jamais à conclure
    # sur le distant.
    local local_ref_sha=""
    local_ref_sha=$(git -C "$WORKTREE_DIR" rev-parse --verify "origin/$BRANCH" 2>/dev/null || true)

    # DEUX drapeaux, et le second n'est pas un luxe : `remote_has_branch` répond
    # « faut-il traiter ce distant comme portant la branche ? » (une décision, qui
    # retombe sur le prédicat local quand on n'a pas pu mesurer), tandis que
    # `remote_known_absent` répond « l'absence a-t-elle été MESURÉE ? » (un fait).
    # Les confondre ferait dire au diagnostic « remote has no branch » sur un
    # `ls-remote` qui n'a pas répondu — c'est-à-dire affirmer une mesure qu'on n'a
    # pas faite, le défaut mika#2304 que ce ticket existe pour fermer, reproduit
    # une cellule plus loin. Seul le bras `1)` arme ce second drapeau.
    local remote_has_branch=0
    local remote_known_absent=0
    case "$remote_rc" in
        0) remote_has_branch=1 ;;
        1) remote_has_branch=0; remote_known_absent=1 ;;
        *)
            # INDÉTERMINÉE : le distant n'a pas répondu. On retombe sur le
            # prédicat d'aujourd'hui et on le DIT — un repli silencieux se
            # lirait comme une mesure.
            #
            # Forme `if` plutôt que `[ … ] && x=y`, et la raison est mesurée
            # plutôt que supposée : les handlers sourcent ce fichier sous
            # `set -e`, où une telle chaîne rend non-zéro quand le test échoue.
            # Elle TRAVERSE à cette position — une liste `&&` au milieu d'une
            # fonction est exemptée — et elle mordrait si un éditeur la
            # déplaçait en dernière commande de fonction, où son rc devient
            # celui de la fonction (mesuré : rc=1). La forme `if` retire la
            # question au lieu de la faire dépendre de la position de la ligne.
            if [ -n "$local_ref_sha" ]; then remote_has_branch=1; fi
            echo "push_branch: remote existence undetermined for $BRANCH (ls-remote rc=$remote_rc) — falling back to the local tracking ref (mika#2626)" >&2
            # …et dans le RESULT, pour la MÊME raison que la ligne `Stale-ref:`
            # plus bas : le stderr d'avant-pilote est structurellement perdu sur
            # un dispatch qui réussit (classe mika#2050), donc une ligne qui n'y
            # vit que sur stderr n'est lue par personne. Ce chemin est le seul
            # où l'ancien prédicat décide encore du mode, et quand la ref
            # orpheline égale HEAD le court-circuit `ahead == 0` rend 0 sans
            # écrire une seule ligne — un silence total là où le réseau a
            # échoué. Citer la doctrine pour une ligne et l'ignorer pour sa
            # sœur, c'était la citer sans l'appliquer.
            RESULT="${RESULT}
Remote-probe: existence of origin/$BRANCH could not be measured (ls-remote rc=$remote_rc) — push mode decided from the local tracking ref (mika#2626)"
            ;;
    esac

    # mika#2626 R-c, première moitié : une ref de suivi locale que le distant ne
    # porte plus est une anomalie d'hygiène du checkout partagé, et elle est
    # nommée MÊME QUAND LE PUSH ABOUTIT — c'est ce qui permettra de compter la
    # population avant de décider s'il faut l'élaguer (suivi nommé au plan).
    # La ligne va dans le RESULT et pas seulement sur stderr : le stderr
    # d'avant-pilote est structurellement perdu sur un dispatch qui réussit
    # (classe mika#2050, Signaux M et Q), donc une surface que personne ne lit
    # reproduirait ce défaut-là.
    if [ "$remote_has_branch" -eq 0 ] && [ -n "$local_ref_sha" ]; then
        echo "push_branch: stale local tracking ref origin/$BRANCH at $local_ref_sha — remote has no such branch (mika#2626)" >&2
        RESULT="${RESULT}
Stale-ref: origin/$BRANCH points at $local_ref_sha locally but the remote has no such branch (mika#2626) — pushing as first-push"
    fi

    # mika#3038, AC3 : une branche que le merge de sa PR a supprimée d'`origin`
    # n'y est pas recréée quand elle n'apporte rien à `origin/main`.
    #
    # LE TERME EST SUR `remote_known_absent`, PAS SUR `remote_has_branch`, et la
    # distinction est celle que le commentaire à deux cellules d'ici vient
    # d'établir : le second est une DÉCISION qui retombe sur la ref de suivi
    # locale quand la mesure a échoué, le premier est le FAIT d'une absence
    # mesurée. Refuser un push sur une décision, c'est refuser de publier du
    # travail sur un `ls-remote` qui n'a pas répondu — et celui-là, contrairement
    # à une draft fantôme, personne ne le rouvre d'un clic.
    #
    # CE N'EST PAS UNE OPTIMISATION, ET LE RETIRER NE SE RATTRAPE PAS PLUS BAS.
    # Recréer la branche sur `origin` publie zéro octet, mais rend à la fin de
    # vol une branche distante sur laquelle ouvrir une draft — c'est le premier
    # maillon de la chaîne qui a produit #2197, #2702, #2899 et #3034. Le refus
    # de l'AC1 coupe le second ; celui-ci coupe le premier, et chacun des deux
    # tient sans l'autre.
    #
    # Le `return 0` et non un `return 1` : il n'y a rien à publier, donc rien n'a
    # échoué. Un non-zéro ici ferait porter au vol un échec de push qui n'a pas
    # eu lieu.
    local _tree_rc=0
    _branch_tree_equals_main "$WORKTREE_DIR" || _tree_rc=$?
    if [ "$remote_known_absent" -eq 1 ] && [ "$_tree_rc" -eq 0 ]; then
        echo "push_branch.skipped_empty: HEAD tree equals origin/main and the remote has no branch $BRANCH — nothing to publish (mika#3038)" >&2
        # Dans le RESULT, pour la raison des lignes `Remote-probe:` et
        # `Stale-ref:` juste au-dessus : le stderr d'avant-pilote est
        # structurellement perdu sur un dispatch qui réussit (classe mika#2050).
        RESULT="${RESULT}
Push: SKIPPED — the remote has no branch $BRANCH (its PR was merged, which deleted it) and the tree at HEAD is identical to origin/main; re-creating the branch would publish nothing (mika#3038)"
        return 0
    fi
    # Forme `if` et non `[ … ] && _note…`, pour la raison mesurée une cellule
    # plus haut : sous le `set -e` des handlers qui sourcent ce fichier, une
    # telle chaîne devient le rc de la fonction si un éditeur la déplace en
    # dernière commande.
    if [ "$_tree_rc" -eq 2 ]; then _note_tree_compare_undetermined; fi

    # Deux termes, et la CONJONCTION est le correctif. Le premier est la question
    # réellement posée (le distant porte-t-il la branche ?). Le second est que la
    # ref de suivi locale existe, puisque tout le bloc ci-dessous la LIT
    # (`origin/$BRANCH..HEAD`, `merge-base --is-ancestor`) : un distant qui porte
    # la branche sans ref locale correspondante — fetch partiel — entrerait sinon
    # dans un bloc qui compte contre une ref absente, rendrait ahead=0 et
    # produirait un `return 0` muet. Sur l'issue indéterminée les deux termes se
    # réduisent au prédicat d'aujourd'hui, par construction.
    if [ "$remote_has_branch" -eq 1 ] && [ -n "$local_ref_sha" ]; then
        # Existing-remote case — state (a)/(b). Push only if HEAD is ahead of
        # the remote-tracking branch; ahead==0 is state (a), a clean no-op.
        #
        # mika#2626: ce court-circuit vit SOUS la branche « distant présent »,
        # et c'est la seconde moitié silencieuse du défaut. Sur un distant
        # absent, `origin/$BRANCH..HEAD` compte contre une ref orpheline et peut
        # rendre 0 alors qu'il y a tout à pousser : un correctif qui n'aurait
        # déplacé que le choix de mode aurait laissé cette population en no-op.
        local ahead
        ahead=$(git -C "$WORKTREE_DIR" rev-list "origin/$BRANCH..HEAD" --count 2>/dev/null || echo 0)
        [ "${ahead:-0}" -eq 0 ] && return 0

        # Ancestry check (mika#1364 KTD-1): determine if origin/$BRANCH is an
        # ancestor of HEAD (fast-forward) or not (diverged — rebase rewrote
        # history). Only the diverged case needs --force-with-lease.
        # Exit codes: 0 = is ancestor, 1 = not ancestor, 128+ = error.
        local ancestry_rc=0
        git -C "$WORKTREE_DIR" merge-base --is-ancestor "origin/$BRANCH" HEAD 2>/dev/null || ancestry_rc=$?
        if [ "$ancestry_rc" -eq 0 ]; then
            push_mode="fast-forward"
        elif [ "$ancestry_rc" -eq 1 ]; then
            push_mode="diverged"
        else
            # Ancestry probe itself errored (shallow clone, missing objects).
            # Fall back to plain push — this is current behavior, not a
            # regression. If the remote diverged, the push will reject as
            # non-fast-forward and land in the FAILED arm below. We do NOT
            # silently force on uncertain state (mika#1364 F2).
            push_mode="fast-forward"
            echo "WARN: push_branch ancestry probe failed (rc=$ancestry_rc) — falling back to plain push" >&2
        fi
    fi
    # First-push case (no origin/$BRANCH ref) — always push.
    # (Sub-PR 7b retired the Class D recovery shim's first-push path;
    # this helper is now the sole git-push site for dev-groom dispatches.)

    # Push with upstream tracking (-u sets upstream on first push).
    # Diverged branches use --force-with-lease to land rebased history
    # without clobbering concurrent remote advances (mika#1364 KTD-1).
    #
    # Race-recovery (mika#1857, rupture B — 30% of pilot-throughput failures):
    # A single-shot push can fail with "remote advanced since fetch" when the
    # remote branch changed between our initial `git fetch origin $BRANCH`
    # (line 1281) and this push (~2 min later). Concurrent activity that
    # advances the remote branch: staleness-check workflow adding labels /
    # pushing metadata commits, main-branch merges reflected on the branch,
    # sibling pushes. The single-shot behavior stranded commits local-only
    # in incidents #22/#23/#24 (2026-07-27).
    #
    # `_push_with_rebase_retry` wraps push_cmd in a bounded retry chain:
    # on race-shaped rejection, fetch origin/main + rebase + retry (max 2
    # attempts). Non-race failures (credential, network, hook rejection) do
    # NOT retry — the race detection is `rejected|fetch first|remote contains
    # work` substring match. Rebase conflicts abort the rebase and bail to
    # the existing FAILED path, preserving the wip-rescue draft flow.
    local push_err
    push_err=$(mktemp /tmp/push-branch-err-XXXXXX)
    if _push_with_rebase_retry "$push_mode" "$push_err"; then
        echo "push_branch: pushed $BRANCH to origin (mode=$push_mode)" >&2
        RESULT="${RESULT}
Push: pushed to origin/$BRANCH (mode=$push_mode)"
    else
        local push_err_content
        push_err_content=$(cat "$push_err" 2>/dev/null)
        echo "WARN: push_branch_failed for $BRANCH — commits remain local-only" >&2
        cat "$push_err" >&2
        # Distinguish lease-stale abort from other push failures (mika#1364).
        # After the retry-with-rebase loop, if we still see race-shaped errors,
        # the retry either exhausted or the rebase failed — either way, the
        # commits are stranded and the FAILED semantics stand.
        #
        # mika#2626 R-c, seconde moitié (AC4) : cette classification est
        # CONDITIONNÉE à l'existence distante. « remote advanced since fetch »
        # était un énoncé FAUX sur l'incident du 2026-10-01 — le distant ne
        # portait aucune ref, donc rien n'avait pu avancer — et un message qui
        # affirme avec autorité ce qui n'a pas eu lieu est la classe mika#2304.
        # Le qualificatif de ref orpheline est conditionnel : un vrai first-push
        # rejeté n'en a pas, et lui en prêter une serait le même défaut inversé.
        #
        # Forme `if` plutôt que `[ … ] && x=y`, même raison mesurée qu'au site
        # de résolution du mode ci-dessus, et elle pèse plus ici : ce bloc est
        # sur le chemin de RÉCUPÉRATION d'un push échoué, donc l'endroit du
        # fichier où une mort au déplacement coûterait le plus cher.
        #
        # Le prédicat est `remote_known_absent`, jamais `remote_has_branch` : sur
        # un `ls-remote` qui n'a pas répondu, l'absence n'a pas été mesurée, et
        # cette ligne retomberait alors sur le message d'avant le correctif —
        # qui n'affirme rien de non mesuré. Les deux sites au-dessus lisent bien
        # `remote_has_branch`, eux : ils portent un second terme
        # (`-n "$local_ref_sha"`) qui les rend justes des deux côtés.
        local orphan_note=""
        if [ -n "$local_ref_sha" ]; then
            orphan_note=" (local origin/$BRANCH is a stale tracking ref at $local_ref_sha)"
        fi
        if [ "$remote_known_absent" -eq 1 ]; then
            RESULT="${RESULT}
Push: FAILED — remote has no branch $BRANCH${orphan_note}; commits remain local-only on $BRANCH"
        elif grep -q -- "stale info\|expected old/new\|failed to push" <<<"$push_err_content"; then
            RESULT="${RESULT}
Push: FAILED — remote advanced since fetch (lease aborted); commits remain local-only on $BRANCH"
        else
            RESULT="${RESULT}
Push: FAILED — commits remain local-only on $BRANCH"
        fi
    fi
    rm -f "$push_err"
}

# `_push_with_rebase_retry` — race-recovery wrapper for _push_branch's push_cmd
# (mika#1857, rupture B). Attempts push up to MAX_ATTEMPTS times; on race-shaped
# rejection, fetches origin/main and rebases the current branch before retrying.
# Non-race failures short-circuit (no retry). Rebase conflicts abort and bail
# to caller's FAILED path.
#
# Inputs:
#   $1 = push_mode ("diverged"|"fast-forward"|"first-push") — controls whether
#        we use --force-with-lease or plain push
#   $2 = err_file  — mktemp path the caller uses to capture stderr for post-fail
#        classification (mika#1364 lease-stale detection)
#
# Reads globals set by _push_branch: WORKTREE_DIR, BRANCH
# Writes stderr on retry attempts + rebase abort for operator observability.
#
# Returns 0 on eventual push success, 1 on unrecoverable failure.
_push_with_rebase_retry() {
    local push_mode="$1"
    local err_file="$2"
    local max_attempts=2
    local attempt=1
    local push_cmd

    # Reconstruct the push_cmd based on mode (mirrors caller's construction).
    # Post-rebase attempts always use --force-with-lease because the rebase
    # rewrote history — a plain push would non-ff-reject even after fetching
    # the remote's new state.
    if [ "$push_mode" = "diverged" ]; then
        push_cmd=(git -C "$WORKTREE_DIR" push --force-with-lease="$BRANCH:origin/$BRANCH" -u origin "$BRANCH")
    else
        push_cmd=(git -C "$WORKTREE_DIR" push -u origin "$BRANCH")
    fi

    while [ "$attempt" -le "$max_attempts" ]; do
        # Truncate err_file for this attempt so the caller's post-fail parsing
        # sees only the LAST attempt's stderr (mika#1364 lease-stale detection).
        : > "$err_file"

        if "${push_cmd[@]}" >/dev/null 2>"$err_file"; then
            [ "$attempt" -gt 1 ] && echo "_push_with_rebase_retry: succeeded on attempt $attempt/$max_attempts after rebase (branch=$BRANCH)" >&2
            return 0
        fi

        # Classify: is this a push-race (recoverable) or a hard failure
        # (credential/network/hook — do NOT retry)?
        # Broad match across git versions:
        #   - "rejected"           — most git versions
        #   - "fetch first"        — hint line on non-ff reject
        #   - "remote contains work" — verbose form
        # A lease-stale rejection also matches "rejected" (git's shared prefix).
        if ! grep -qE 'rejected|fetch first|remote contains work' "$err_file"; then
            # Non-race failure — do NOT retry. Bail immediately so the caller's
            # FAILED path fires with the original stderr.
            [ "$attempt" -gt 1 ] && echo "_push_with_rebase_retry: non-race failure on attempt $attempt — bailing" >&2
            return 1
        fi

        # If this was the last attempt, do NOT rebase (nothing to retry after) —
        # bail with the race-shaped stderr so caller's mika#1364 branch fires.
        if [ "$attempt" -ge "$max_attempts" ]; then
            echo "_push_with_rebase_retry: exhausted $max_attempts attempts on race errors — bailing to draft rescue (branch=$BRANCH)" >&2
            return 1
        fi

        echo "_push_with_rebase_retry: race-shaped rejection on attempt $attempt/$max_attempts — fetching + rebasing (branch=$BRANCH)" >&2

        # Fetch fresh origin/main. Fetch failure = network/auth — do not retry.
        if ! git -C "$WORKTREE_DIR" fetch origin main >/dev/null 2>&1; then
            echo "_push_with_rebase_retry: fetch origin main failed — bailing (branch=$BRANCH)" >&2
            return 1
        fi

        # Rebase onto fresh origin/main. Conflicts → abort + bail.
        # The abort leaves the branch in pre-rebase state so caller's existing
        # wip-rescue draft path can push the un-rebased commits (with the
        # wip-rescue label indicating operator must resolve conflicts manually).
        if ! git -C "$WORKTREE_DIR" rebase origin/main >/dev/null 2>&1; then
            echo "_push_with_rebase_retry: rebase conflict — aborting rebase + bailing to draft rescue (branch=$BRANCH)" >&2
            git -C "$WORKTREE_DIR" rebase --abort >/dev/null 2>&1 || true
            return 1
        fi

        echo "_push_with_rebase_retry: rebase succeeded on attempt $attempt — retrying push (branch=$BRANCH)" >&2

        # After a successful rebase, history was rewritten — the next push
        # MUST use --force-with-lease even if the original push_mode was
        # "fast-forward" or "first-push". Swap to lease-guarded push.
        push_cmd=(git -C "$WORKTREE_DIR" push --force-with-lease="$BRANCH:origin/$BRANCH" -u origin "$BRANCH")

        attempt=$((attempt + 1))
    done

    # Unreachable — the loop exits via early return or exhausts on line 1394.
    # Defensive: bail if we somehow fall through.
    return 1
}

# ---------------------------------------------------------------------------
# mika#2151 — the rescue net announces its arrival in an already-open PR.
#
# The net (mika#1282 dirty-worktree, mika#1383 trailing content) commits pilot
# work and pushes it. When the branch already carries an open PR, that content
# enters a PR someone may already have stamped, and nothing said so. PR#2147 is
# the measured case: a formal QA approval comment at 00:46:51Z, a second rescue
# commit at 04:40:45Z, and a human writing the invalidation notice BY HAND 128
# seconds later. The mechanism held the proof and spent none of it.
#
# THE TRIGGER IS "A PR IS OPEN", NEVER "A PR IS APPROVED". At 04:40:45Z no
# review had ever reached the APPROVED state — the first one is 04:49:33Z, nine
# minutes LATER. The stamp in force was prose in a comment. A design keyed on
# reviewDecision would have stayed silent on the very incident that motivated
# it. Dismissal is a secondary, conditional gesture; the comment carries AC1.
#
# These functions sit here, after the push helpers, because signalling is
# strictly a post-push concern: a commit that never reached origin changed
# nothing an operator can see, so there is nothing to announce.
# ---------------------------------------------------------------------------

# Record a rescue commit on the per-dispatch accumulator. Called from every
# site that produces a `wip(` rescue commit, BEFORE its push — the accumulator
# is about what the net produced, not about what reached origin.
#
# An accumulator, not a boolean: PR#2147 took TWO mika#1282 rescues in one
# lineage (e3fe1724 then 628099ef) and a boolean would have reported one.
#
# Not scoped to dev-pilot, unlike RESCUED_DIRTY_WORKTREE (which gates draft-PR
# creation). Since mika#2031 the net also covers dev-groom, and a regroom
# redispatched onto a branch carrying an open PR is the same danger.
#
# Reads: WORKTREE_DIR. Writes: RESCUE_COMMITS.
_record_rescue_commit() {
    local _sha
    _sha=$(git -C "$WORKTREE_DIR" rev-parse HEAD 2>/dev/null || true)
    [ -n "$_sha" ] || return 0
    RESCUE_COMMITS="${RESCUE_COMMITS:+${RESCUE_COMMITS}
}${_sha}"
}

# The recorded SHAs not yet reported on a PR, one per line, empty when none.
# Set difference done with `case` rather than `grep -f`: an empty SIGNALLED set
# is the common case, and an empty grep pattern matches every line — which
# would silently report "nothing pending" on the first rescue of every dispatch.
_unsignalled_rescue_commits() {
    local _sha _seen
    _seen="
${RESCUE_COMMITS_SIGNALLED:-}
"
    while IFS= read -r _sha; do
        [ -n "$_sha" ] || continue
        case "$_seen" in
            *"
${_sha}
"*) continue ;;
        esac
        printf '%s\n' "$_sha"
    done <<< "${RESCUE_COMMITS:-}"
}

# Move SHAs into the reported set so the second call site does not repeat what
# the first already said. Reset per dispatch (in _run_claude_pilot), so a LATER
# dispatch that rescues again speaks again.
_mark_rescue_commits_signalled() {
    local _list="${1:-}"
    [ -n "$_list" ] || return 0
    RESCUE_COMMITS_SIGNALLED="${RESCUE_COMMITS_SIGNALLED:+${RESCUE_COMMITS_SIGNALLED}
}${_list}"
}

# Announce, on the PR itself, that the net just committed into it.
#
# Cost model, and the entry guard is the whole of it:
#   N1 — no rescue happened (the majority case of a healthy loop): the guard
#        returns 0 BEFORE any `gh` call. Zero latency, zero quota, no network
#        dependency added to a dispatch that did nothing wrong.
#   N2 — a rescue happened, no PR is open (the nominal case of AC2): one
#        `gh pr list` read, zero mutation. Irreducible — "is a PR open?" cannot
#        be answered without asking — and paid only by a dispatch that has
#        already committed rescued work.
#
# Every gesture is fail-open. The commits are on the branch and pushed by the
# time this runs; it only ever writes ALONGSIDE them, so no path here can fail
# the dispatch or lose the work (AC3).
#
# Reads: REPO, BRANCH, WORKTREE_DIR, ISSUE_NUM, SESSION_ID, LOG_ID,
#        RESCUE_COMMITS, RESCUE_COMMITS_SIGNALLED.
# Writes: RESULT, RESCUE_COMMITS_SIGNALLED.
_signal_rescue_into_open_pr() {
    [ -n "${REPO:-}" ] && [ -n "${BRANCH:-}" ] && [ -n "${WORKTREE_DIR:-}" ] || return 0

    local _pending
    _pending=$(_unsignalled_rescue_commits)
    [ -n "$_pending" ] || return 0

    local _open_pr
    _open_pr=$(gh pr list --repo "senara-solutions/$REPO" --head "$BRANCH" \
                 --state open --json number,reviewDecision --jq '.[0] // empty' 2>&9 || true)

    if [ -z "$_open_pr" ]; then
        # AC2. The net commits and pushes exactly as before; the only difference
        # is one read. No PR write, no RESULT line, one line of stderr.
        echo "rescue_signal.no_open_pr: branch=${BRANCH} rescued=$(printf '%s' "$_pending" | tr '\n' ' ')" >&2
        _mark_rescue_commits_signalled "$_pending"
        return 0
    fi

    local _n _decision
    _n=$(printf '%s' "$_open_pr" | jq -r '.number // empty' 2>/dev/null || true)
    _decision=$(printf '%s' "$_open_pr" | jq -r '.reviewDecision // empty' 2>/dev/null || true)
    if [ -z "$_n" ]; then
        # Do NOT mark signalled: the answer was unreadable, not negative. The
        # second call site gets another chance at it.
        echo "rescue_signal.pr_list_unparseable: branch=${BRANCH} payload=$(printf '%s' "$_open_pr" | head -c 200)" >&2
        return 0
    fi

    # --- Gesture 1: the comment. This is what carries AC1. ---
    # It is posted FIRST and unconditionally, so a token without dismissal
    # rights (see the mika#2151 Step 0 probe) still leaves the operator told.
    local _body_file _sha _subject _stat _cumulative
    _body_file=$(mktemp "${TMPDIR:-/tmp}/mika-rescue-signal.XXXXXX")
    {
        printf '## Le filet de récupération a commité dans cette PR (mika#2151)\n\n'
        printf 'Le contenu de cette PR a changé **après** son ouverture : `dispatch-lib` a sauvé du travail que la session pilote avait écrit sans le commiter. Une approbation ou une revue antérieure à ces commits **ne les couvre pas**.\n\n'
        printf '### Commits ajoutés par le filet\n\n'
        while IFS= read -r _sha; do
            [ -n "$_sha" ] || continue
            _subject=$(git -C "$WORKTREE_DIR" log -1 --format='%h %s' "$_sha" 2>/dev/null \
                       || printf '%s (sujet illisible)' "$_sha")
            _stat=$(git -C "$WORKTREE_DIR" diff --shortstat "${_sha}^" "$_sha" 2>/dev/null || true)
            printf -- '- `%s`\n  %s\n' "$_subject" "${_stat:-<shortstat indisponible>}"
        done <<< "$_pending"
        _cumulative=$(git -C "$WORKTREE_DIR" diff --shortstat origin/main...HEAD 2>/dev/null || true)
        printf '\n### Delta cumulé de la branche\n\n'
        printf '`git diff --shortstat origin/main...HEAD` : %s\n\n' "${_cumulative:-<indisponible>}"
        printf '### Provenance\n\n'
        printf -- '- Ticket : `%s#%s`\n' "${REPO:-<inconnu>}" "${ISSUE_NUM:-<inconnu>}"
        printf -- '- Session pilote : `%s`\n' "${SESSION_ID:-unknown}"
        printf -- '- Log : `%s`\n' "${LOG_ID:-unknown}"
        printf -- '- Branche : `%s`\n' "$BRANCH"
        printf -- '\nPosté par `dispatch-lib` (mika#2151). Le geste équivalent était écrit à la main jusqu'"'"'ici.\n'
    } > "$_body_file"

    if gh pr comment "$_n" --repo "senara-solutions/$REPO" --body-file "$_body_file" 2>&9; then
        echo "rescue_signal.commented: pr=${_n} branch=${BRANCH}" >&2
    else
        echo "rescue_signal.comment_failed: pr=${_n} branch=${BRANCH} — the rescue commits are on the branch and pushed; only the notice failed" >&2
    fi
    rm -f "$_body_file"

    # --- Gesture 2: the label. Makes the class greppable across PRs. ---
    if ! gh pr edit "$_n" --repo "senara-solutions/$REPO" --add-label "rescue-after-review" 2>&9; then
        echo "rescue_signal.label_failed: pr=${_n} label=rescue-after-review" >&2
    fi

    # --- Gesture 3: the dismissal. Conditional and secondary. ---
    # On the founding incident this would NOT have fired (no APPROVED state at
    # 04:40:45Z), and its absence must never suppress the comment above.
    #
    # `PUT …/dismissals` rather than `gh pr review --request-changes`: the
    # latter refuses to act on a PR the token authored ("Can not request changes
    # on your own pull request"), which is exactly mika-platform-bot[bot]'s
    # position on every rescue PR. Dismissal depends only on write access.
    #
    # It is also the machine brake: a DISMISSED review fails
    # ci_success_handler.rs:716's `state != "APPROVED"` rejection, so the
    # auto-merge gate closes without touching the Rust engine.
    local _dismissed=0
    if [ "$_decision" = "APPROVED" ]; then
        local _review_ids _id
        _review_ids=$(gh api "/repos/senara-solutions/$REPO/pulls/$_n/reviews" \
                        --jq '.[] | select(.state=="APPROVED") | .id' 2>&9 || true)
        while IFS= read -r _id; do
            [ -n "$_id" ] || continue
            if gh api --method PUT \
                 "/repos/senara-solutions/$REPO/pulls/$_n/reviews/$_id/dismissals" \
                 -f message="dispatch-lib (mika#2151) : le filet de récupération a commité sur cette branche après cette approbation. L'approbation ne couvre plus le contenu de la PR — voir le commentaire détaillant les commits ajoutés." \
                 -f event=DISMISS 2>&9; then
                _dismissed=$((_dismissed + 1))
            else
                echo "rescue_signal.dismiss_failed: pr=${_n} review=${_id} — approval left in place (token may lack pull_requests:write); the comment above still stands" >&2
            fi
        done <<< "$_review_ids"
    fi

    # Carry the fact into the callback so the parent task records it too — the
    # PR comment is for the operator, this line is for the ledger. Deliberately
    # NOT routed through _set_pr_status_line: that helper owns the single
    # canonical `PR:`/`NO_PR:` line and this is neither.
    local _count _dismiss_note
    _count=$(printf '%s\n' "$_pending" | grep -c '[^[:space:]]' || true)
    _dismiss_note=""
    [ "$_dismissed" -gt 0 ] && _dismiss_note="; ${_dismissed} stale approval(s) dismissed"
    RESULT="${RESULT}
Rescue-signal (mika#2151): ${_count} rescue commit(s) landed in already-open PR #${_n} on ${BRANCH}. A notice was posted there and the \`rescue-after-review\` label applied${_dismiss_note}."

    _mark_rescue_commits_signalled "$_pending"
    return 0
}

_check_duplicate_commits() {
    # Pre-push guard: detect commits on the branch that are patch-equivalent
    # to commits already on origin/main. These duplicates cause
    # mergeable=CONFLICTING on GitHub even though content is identical.
    # See mika#784 for the observed failure mode.
    #
    # Uses git log --cherry-mark --right-only which shows commits on HEAD
    # that do NOT have a patch-equivalent on origin/main. By inverting
    # (--left-right --cherry-mark), we can detect commits marked as '='
    # (equivalent on both sides).

    [ -n "$WORKTREE_DIR" ] || return 0

    # Fetch fresh main to compare against.
    # Failure-open: if fetch fails (network, auth), skip the guard but warn.
    # Rationale: don't block push on connectivity; but surface the degraded state
    # so dispatch logs show the guard was skipped. (review-guide.md § Single Responsibility)
    if ! git -C "$WORKTREE_DIR" fetch origin main 2>/dev/null; then
        echo "WARN: duplicate-commit guard skipped — could not fetch origin/main" >&2
        return 0
    fi

    # Find commits on HEAD that are patch-equivalent to commits on origin/main.
    # --cherry-mark marks equivalent commits with '=' prefix.
    # --right-only shows only commits on the right side (HEAD).
    # Equivalent commits on HEAD = duplicates that will conflict.
    local duplicates
    duplicates=$(git -C "$WORKTREE_DIR" log --cherry-mark --right-only \
        --format="%m %H %s" origin/main...HEAD 2>/dev/null \
        | grep "^=" || true)

    [ -z "$duplicates" ] && return 0

    # Duplicates found — attempt automatic rebase to clean them up
    echo "WARN: duplicate-commit guard found patch-equivalent commits on branch:" >&2
    echo "$duplicates" >&2
    echo "Attempting rebase onto origin/main to deduplicate..." >&2

    # Capture rebase stderr instead of discarding to /dev/null (mika#1364 AC#4).
    local dedup_rebase_err
    dedup_rebase_err=$(mktemp "${TMPDIR:-/tmp}/dispatch-lib-dedup-rebase-err.XXXXXX")
    if git -C "$WORKTREE_DIR" rebase origin/main 2>"$dedup_rebase_err"; then
        echo "Rebase succeeded — duplicate commits resolved." >&2
        rm -f "$dedup_rebase_err"
        return 0
    fi

    # Rebase failed — capture reason BEFORE --abort resets the index.
    local dedup_conflicts dedup_reason
    dedup_conflicts=$(git -C "$WORKTREE_DIR" diff --name-only --diff-filter=U 2>/dev/null | tr '\n' ' ')
    dedup_reason=$(cat "$dedup_rebase_err" 2>/dev/null | head -20)
    git -C "$WORKTREE_DIR" rebase --abort 2>/dev/null || true
    rm -f "$dedup_rebase_err"
    echo "ERROR: duplicate-commit rebase failed. Branch has commits equivalent to main:" >&2
    echo "$duplicates" >&2
    echo "Rebase stderr: ${dedup_reason:-<empty>}" >&2
    RESULT="${RESULT}
Dedup-rebase failed (${dedup_conflicts:+conflict: $dedup_conflicts}${dedup_conflicts:-other}): ${dedup_reason:-<no stderr>}"
    return 1
}

# ============================================================================
# Iterate-loop primitives (mika#1271 contract refactor — Phase A/B/C).
#
# These helpers are wired into `_iterate_groom_loop` and into
# `_post_flight_recovery`, which calls `_find_issue_plan` on every dev-groom
# dispatch — they are NOT dormant. The original v1 note claiming "no call
# sites in the live dispatch path" was left behind when the wiring landed, and
# it hid the blast radius of mika#2038: the plan this function picks is written
# into the issue body as the `> - **Plan:**` callout, which `_detect_plan_on_branch`
# later reads back to build the pilot's entry command. See
# docs/plans/2026-05-25-003-feat-1271-iterate-loop-state-machine-plan.md.
# ============================================================================

_plan_header_claimed_issues() {
    # mika#2038: every issue number the plan's header zone claims, one per line
    # (empty when it claims none).
    #
    # The claim pattern is deliberately WIDER than tier 2's match pattern.
    # Tier 2 requires `mika[[:space:]]?(issue)?#N`; the founding incident's
    # header is `**Issue:** #539` — no `mika` prefix — so a tier-2-shaped probe
    # would not see it and the bug would have survived the fix. It also reads
    # the bare-numeric YAML shapes (`issue: 1679`, `number: 3030`) that
    # mika#1617 taught tier 3, and tolerates an org/repo prefix
    # (`issue: senara-solutions/mika#1772`).
    #
    # Three deliberate narrowings, each found by probing real plans rather than
    # fixtures — every one of them costs a false negative when it is missing:
    #   - The label starts the line (optionally after a list dash and bold
    #     markers), exactly as tier 2 anchors its own match. Unanchored, `id`
    #     matched inside `groom_session_id: 557a7808-…` and refuted mika#1469's
    #     own plan with a claim of "issue 557"; `Related issue: #456` was read
    #     as ownership rather than as the cross-reference it is; and the prose
    #     `The issue: 3 phases remain` claimed issue 3.
    #   - `id` is not a refuting label at all. `session_id`, `run_id` and friends
    #     are common in plan frontmatter and almost never carry an issue number,
    #     so reading them as claims costs false negatives and buys nothing.
    #   - Every `#N` on a label line counts, not just the last one: a greedy
    #     single-match read of `**Ticket:** mika#1772/#1773` saw only 1773 and
    #     would have refuted that plan for its own issue 1772.
    # Tier 3's broad scan still reads `id:` and unanchored prose — it is looking
    # for a reason to ACCEPT, where a wrong guess is recoverable and the
    # refutation below is the compensating guard. Refutation looks for a reason
    # to REJECT, where a wrong guess hides a plan that exists.
    #
    # Header zone is the first 20 lines, the same scope tier 2 uses: body prose
    # quoting another ticket's header must not be read as a claim (the
    # false-positive mika#1421's v1 self-test hit).
    #
    # mika#2606 — what the narrowings above do NOT describe is what the pattern
    # could not REACH. This comment carefully said what the pattern refuses and
    # never once what it misses, and that is why the defect survived: measured on
    # the 165 plans of 2026-09, the reader saw 39 headers and missed 126, of which
    # 112 carry a real label line. The guard above therefore refuted nothing on
    # most recent plans — it did not fail, it was mute, which is the mika#2205
    # class (a guard nobody has exercised reads exactly like a guard that works).
    # Our plans are written in French and put a space before the colon, and they
    # often sit their header in a quote block. Three shapes were unreachable:
    #   - `Ticket :` — the space before the colon (French typography);
    #   - `**Ticket** :` — the bold CLOSES before the colon, a second and
    #     distinct shape from `**Ticket :**` where the space is inside the bold;
    #   - `> Ticket :`, `> - **Ticket :**` — the header in a quote block.
    #
    # The prefix and the label/value separator are therefore defined ONCE, as
    # `hdr` and `sep`, and interpolated into BOTH patterns. That single site is
    # the load-bearing part, not an elegance: the `grep` reads `#N` while the
    # `sed` strips the prefix to expose a bare numeric value, so each carried its
    # own copy of the prefix. Widening the `grep` alone leaves the `sed` blind on
    # the very lines the `grep` just admitted — measured, `issue : 1679`,
    # `> issue: 1679` and `> issue : 1679` all return empty while every `#N`
    # fixture stays green. A half-fix is green on every `#N` shape and silently
    # broken on the bare-numeric ones: this ticket's own failure class, one notch
    # later. One variable consumed by both makes the desynchronisation
    # inexpressible rather than detected afterwards — the single-reader doctrine
    # the house had to engrave for `grooming_marker` (mika#2158) and for
    # `parse_log_llm_bodies` (mika#2220).
    #
    # What bounds the risk, stated precisely — because the tempting version of
    # this sentence is FALSE. On a header that ALREADY claimed something,
    # widening only grows the claimed set, and refutation requires that NONE of
    # the claimed numbers is the target, so a larger set makes refutation less
    # likely: that is why a header transcribing its ticket's title
    # (`… issue#2606 — … #2038 …`, ~50 plans) claiming both numbers is neutral.
    # But the dominant transition here is empty -> non-empty, and that one is
    # NOT monotone: `_plan_header_refutes_issue` reads an empty set as "no
    # refutation", so ~120 plans go from structurally unrefutable to refuting
    # every target they do not name. That is the POINT of this change, not a
    # side effect — and what makes it safe is not an invariant but a
    # measurement: 0 lost tier-1 selections across 484 canonical issue slots of
    # 1011 plans, because a plan's own header names its own number.
    #
    # The corollary is the reason the quote prefix is bounded to ONE `>`. Our
    # issue bodies carry their own `> - **Ticket:**` callouts, so a plan quoting
    # a ticket body inside its 20-line header zone produces `> > - **Ticket:**`
    # — a FOREIGN header, in a zone chosen precisely to keep quoted foreign
    # headers out (the false positive mika#1421's v1 self-test hit). Unbounded
    # nesting would read it as this plan's own claim and refute the plan for its
    # real ticket. Bounding to one `>` costs nothing measurable (0 plans change
    # across the corpus) and every real quote-block header we write uses one.
    local candidate="$1"
    [ -n "$candidate" ] && [ -r "$candidate" ] || return 0
    # POSIX classes, not `\s`: this function is already written in them, and two
    # different tools share these patterns.
    local hdr='^[[:space:]]*(>[[:space:]]*)?(-[[:space:]]+)?(\*\*)?'
    local sep='(\*\*)?[[:space:]]*(:\*\*|:)'
    local label_lines
    label_lines=$(head -n 20 "$candidate" 2>/dev/null \
        | grep -iE "${hdr}(ticket|issue|number)${sep}")
    [ -n "$label_lines" ] || return 0
    {
        # Every `#N` on a label line, not just the last: a header may name two
        # tickets in one field (`**Ticket:** mika#1772/#1773`).
        printf '%s\n' "$label_lines" | grep -oE '#[0-9]+' | tr -d '#'
        # A bare numeric value sitting directly after the label (`issue: 1679`),
        # and ONLY when the number is the whole value. A prefix match reads 2026
        # out of `**Ticket:** 2026-09-30`, 1 out of `number : 1.2.3` and 3 out of
        # `Issue : 3 phases remain` — a claim on something that is not an issue
        # number at all, which refutes the plan for every target including its
        # own. The trailing `[[:space:]]*` absorbs a trailing blank and the `\r`
        # of a CRLF file, so neither turns a real claim into silence.
        printf '%s\n' "$label_lines" \
            | sed -E "s/${hdr}[A-Za-z]+${sep}[[:space:]]*//" \
            | grep -oE '^[0-9]+[[:space:]]*$' | tr -d '[:space:]'
    } | sort -u
}

_plan_header_refutes_issue() {
    # mika#2038: does this plan's header claim an issue OTHER than $2?
    #
    # Refutation, not confirmation. A candidate is rejected only on positive
    # evidence that it belongs to a different ticket. Silence is NOT evidence:
    # 95 of the 745 plans in docs/plans/ carry no issue marker at all, and
    # requiring a positive header match would make every one of them
    # undiscoverable at tier 1 — reopening the false-negative class bound by
    # mika#1421 (n=2), mika#1602 (n=3) and mika#1617 (N=5).
    #
    # A header naming several issues refutes only when NONE of them is the
    # target: a plan for one ticket may legitimately cite others in its title.
    #
    # Args: $1 = candidate path, $2 = target issue number.
    # Returns 0 when refuted, 1 otherwise (including on unreadable input —
    # fail-open, because acceptance is the safe direction here).
    local candidate="$1" issue_num="$2"
    [ -n "$candidate" ] && [ -n "$issue_num" ] || return 1

    local claimed
    claimed=$(_plan_header_claimed_issues "$candidate")
    [ -n "$claimed" ] || return 1

    local n
    while IFS= read -r n; do
        [ "$n" = "$issue_num" ] && return 1
    done <<< "$claimed"

    return 0
}

_plan_filename_issue_slot() {
    # mika#2038: the issue number sitting in the canonical filename slot of
    # `<date>-<NNN>-<type>-<issue>-<slug>-plan.md`, or empty when the name does
    # not honour that shape. Only 255 of 745 real plans do, which is why this
    # ranks survivors (KTD4) and never filters candidates.
    printf '%s' "${1##*/}" \
        | sed -nE 's/^[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]+-[a-z]+-([0-9]+)-.*/\1/p'
}

_plan_is_inherited_unchanged() {
    # mika#3188 — is this file byte-for-byte what `origin/main` already carries?
    #
    # A groom that writes nothing still leaves the plans of previously merged
    # slices sitting in its worktree, inherited from `main`. `_find_issue_plan`
    # found one of those and the producer certified GROOMED a groom that had
    # produced nothing (measured 2026-11-28 on mika#3178, twice). The question
    # this predicate answers is "did THIS groom produce this file?", never
    # "does this ticket have a plan?" — the latter is the grooming gate's
    # question and it stays where it is (KTD1, see `_plan_provenance`).
    #
    # Same instrument as `_confront_launch_plan`'s W and Bm measurements
    # (:14400, :14414), already in production: `hash-object` for the worktree
    # content, `rev-parse origin/main:<rel>` for what main carries.
    #
    # Args: $1 = worktree root, $2 = ABSOLUTE candidate path.
    # Returns 0 only on a measured identity. FAIL-OPEN on every non-measure —
    # path outside the worktree, unhashable file, no `origin/main` or path
    # absent from it — because the doctrine of this file is to refute on
    # evidence and never on absence. A worktree with no `origin/main` (the
    # standalone suites, a shallow clone) keeps finding its plans as before.
    #
    # `_fetch_main_ref_once` (:13255) is deliberately NOT called from here: the
    # post-flight runs after the flight, that helper's idiom is the `set -e`
    # one, and a fetch inside a discovery path would put the network on a route
    # that is local today. We read `origin/main` as it stands.
    #
    # Reads no global — both inputs are arguments, so the predicate is testable
    # in isolation and its scope is legible at every call site.
    local worktree="$1" candidate="$2"
    [ -n "$worktree" ] && [ -n "$candidate" ] || return 1

    local rel="${candidate#"${worktree}/"}"
    # Unchanged prefix ⇒ the candidate is not under this worktree. No measure.
    [ "$rel" != "$candidate" ] || return 1

    local w bm
    w=$(git -C "$worktree" hash-object "$candidate" 2>/dev/null)
    [ -n "$w" ] || return 1
    bm=$(git -C "$worktree" rev-parse --quiet --verify "origin/main:${rel}" 2>/dev/null)
    [ -n "$bm" ] || return 1

    [ "$w" = "$bm" ]
}

_fip_discard_if_inherited() {
    # mika#3188 — the armed half of the filter, factored because it is applied
    # at all THREE tiers of `_find_issue_plan` and three copies of it would be
    # three places to forget. Dropping only the tier-1 winner would not close
    # the defect: tiers 2 and 3 re-scan the whole plans directory and would hand
    # back the very same inherited file (AC4's first risk).
    #
    # Opt-in on `FIND_ISSUE_PLAN_REQUIRE_PRODUCED`, armed at exactly one site —
    # the `dev-groom` arm of `dispatch_claude_pilot`. `_launch_revise_pilot` and
    # the dev-pilot path therefore keep today's behaviour without anyone having
    # to prove it, the perimeter of the change is grep-visible, and the reversal
    # is one line on a tier-1 defect of the loop substrate.
    #
    # Args: $1 = tier label, $2 = absolute candidate path.
    # Returns 0 when the candidate must be discarded, 1 when it must be kept.
    [ "${FIND_ISSUE_PLAN_REQUIRE_PRODUCED:-}" = "1" ] || return 1
    _plan_is_inherited_unchanged "$WORKTREE_DIR" "$2" || return 1

    echo "_find_issue_plan: tier $1 discarded $2 — identical to its version on origin/main, so it is not the product of this groom (mika#3188)" >&2
    FIND_ISSUE_PLAN_INHERITED="${FIND_ISSUE_PLAN_INHERITED}${FIND_ISSUE_PLAN_INHERITED:+, }${2##*/}"
    return 0
}

_find_issue_plan() {
    # Locate the plan file for $REPO#$ISSUE_NUM in $WORKTREE_DIR/docs/plans.
    #
    # Three-tier discovery, evaluated in strict order (first match wins):
    #
    # Tier 1 (filename): glob `*-${ISSUE_NUM}-*-plan.md`, then refute and rank
    #          (the convention most existing plans follow:
    #          e.g. `2026-06-05-001-fix-1407-pilot-push-diagnosis-plan.md`).
    #          mika#2038: the glob matches ANY hyphen-delimited 4-digit run,
    #          wherever it sits in the name — a RustSec advisory id, a year in
    #          a slug, another ticket cited in the plan's title. For
    #          ISSUE_NUM=2026 it matched `rustsec-2026-0097` and a pilot
    #          dispatched for mika#2026 was launched on an April plan about
    #          bumping `rand`. Tier 1 returned first, so tiers 2 and 3 — which
    #          read the header and would have found the right plan — never ran.
    #          The tier now collects every candidate, discards the ones whose
    #          header names a DIFFERENT issue, and ranks the survivors by
    #          filename slot position. The glob stays permissive on purpose:
    #          only 255 of the 745 plans in docs/plans/ honour the
    #          `<date>-<NNN>-<type>-<issue>-` slot, so an exclusive positional
    #          filter would trade this one false positive for ~490 false
    #          negatives — the very class tiers 2 and 3 exist to catch.
    #
    # Tier 2 (anchored header): grep first 20 lines for four prefixes
    #          (`**Ticket:**`, `**Issue:**`, `ticket:`, `issue:`) followed
    #          by `mika ... #${ISSUE_NUM}`. The pilot is instructed to set
    #          `**Ticket:** mika issue#N` in the plan header but may also
    #          name the plan with a date-prefix slug-tail that does NOT
    #          embed the issue number (e.g. mika#771 wrote
    #          `2026-06-06-003-feat-post-condition-guard-send-message-plan.md`).
    #          Without this fallback, `_iterate_groom_loop` returns 1, the
    #          architect is never called, and the ticket lands in a half-state
    #          (plan committed, verdict missing). This is the founding
    #          incident for mika#1421 — bound at n=2 on 2026-06-06 across
    #          mika#1381 (n=1, 11:37Z) and mika#771 (n=2, 17:29Z).
    #          Header-zone scope (20 lines) prevents false-positives from
    #          body prose that quotes other tickets' headers (mika#1421).
    #
    # Tier 3 (broad content scan): grep first 50 lines for bare `#N` or
    #          YAML key patterns (`issue:`, `ticket:`, `number:`, `id:`)
    #          with bare numeric value. Catches plan shapes where the issue
    #          number appears in a non-standard format — parenthesized in
    #          H1, `Closes #N`, YAML `number: N`, etc. Wider zone (50 lines)
    #          covers preamble sections below frontmatter. (mika#1617, N=5.)
    #
    # All tiers apply the >500-byte filter (mika#1033) and return the
    # most-recent match. When `FIND_ISSUE_PLAN_REQUIRE_PRODUCED=1` (armed only
    # on the `dev-groom` arm of `dispatch_claude_pilot`), all three also discard
    # a candidate that is byte-identical to its version on `origin/main`:
    # mika#3188 — on a multi-slice ticket the plans of merged slices sit in the
    # worktree by inheritance, so a groom that wrote nothing was handed the
    # previous slice's plan and certified GROOMED on it.
    #
    # Prints the absolute plan path on success; returns
    # non-zero with no stdout on failure. Callers must check `[ -n ... ]`
    # AND `[ -r ... ]` exactly as before.
    # Cleared on entry, deliberately WITHOUT `local` (same contract as
    # GROOM_LOOP_FAILURE_REASON below): callers read it after the function
    # returns, to tell "no candidate existed" apart from "a candidate existed
    # and was deliberately discarded". Those two states need different operator
    # advice and used to be reported identically. mika#2038.
    FIND_ISSUE_PLAN_REFUTED=""
    # mika#3188: same contract, same reason, a second population. Without this
    # ledger the post-flight would report "_find_issue_plan returned empty …
    # no filename match" while a file DOES sit in the worktree, and send the
    # operator hunting a discovery bug. Also deliberately WITHOUT `local`: the
    # caller reads it after the function returns, and a `local` here would make
    # the three annexed notes permanently empty.
    FIND_ISSUE_PLAN_INHERITED=""
    # mika#3188 — the ANSWER, as a global, so a caller that needs the two
    # ledgers can ask the question in its OWN shell.
    #
    # `VALID_PLAN=$(_find_issue_plan)` is a command substitution, hence a
    # subshell, and a subshell cannot set a variable in its parent — the trap
    # `_plan_provenance` documents at :4941 for `_committed_plan_on_branch` and
    # `_DISPOSITION_FUZZY`. So `FIND_ISSUE_PLAN_REFUTED` has read back empty at
    # the one site built to annex it ever since mika#2038 added it, and
    # `PLAN_REFUTED_NOTE` has been inert there. Measured 2026-11-29 while
    # writing AC1: the ledger populates on a bare call and is empty across a
    # `$( )`. Printing to stdout is kept for the four other callers, which want
    # the path and nothing else; the post-flight now reads this instead, and
    # mika#2038's note comes back to life as a NAMED collateral of mika#3188.
    FIND_ISSUE_PLAN_PATH=""

    [ -n "$WORKTREE_DIR" ] && [ -n "$ISSUE_NUM" ] || return 1

    # Primary: filename-embedded issue number, refuted by header, ranked by slot
    local plan_path candidate claimed
    local in_slot="" off_slot=""
    while IFS= read -r candidate; do
        [ -n "$candidate" ] && [ -r "$candidate" ] || continue
        if _plan_header_refutes_issue "$candidate" "$ISSUE_NUM"; then
            claimed=$(_plan_header_claimed_issues "$candidate" | tr '\n' ' ')
            echo "_find_issue_plan: tier 1 discarded ${candidate} — its header claims issue ${claimed% } not ${ISSUE_NUM}" >&2
            FIND_ISSUE_PLAN_REFUTED="${FIND_ISSUE_PLAN_REFUTED}${FIND_ISSUE_PLAN_REFUTED:+, }${candidate##*/} (claims ${claimed% })"
            continue
        fi
        # mika#3188: before the in_slot/off_slot ranking, exactly like a
        # header-refuted candidate — an inherited file must leave the
        # enumeration, not merely lose the ranking.
        if _fip_discard_if_inherited 1 "$candidate"; then
            continue
        fi
        if [ "$(_plan_filename_issue_slot "$candidate")" = "$ISSUE_NUM" ]; then
            in_slot="${in_slot}${candidate}"$'\n'
        else
            off_slot="${off_slot}${candidate}"$'\n'
        fi
    done < <(find "$WORKTREE_DIR/docs/plans" \
        -name "*-${ISSUE_NUM}-*-plan.md" -size +500c 2>/dev/null \
        | sort -r)

    plan_path=$(printf '%s' "$in_slot" | head -1)
    if [ -n "$plan_path" ]; then
        echo "_find_issue_plan: tier 1 selected ${plan_path} (issue number in the canonical filename slot)" >&2
    else
        plan_path=$(printf '%s' "$off_slot" | head -1)
        [ -n "$plan_path" ] && echo "_find_issue_plan: tier 1 selected ${plan_path} (most recent surviving candidate; none carries the issue number in the canonical filename slot)" >&2
    fi
    if [ -n "$plan_path" ] && [ -r "$plan_path" ]; then
        FIND_ISSUE_PLAN_PATH="$plan_path"
        printf '%s' "$plan_path"
        return 0
    fi

    # Fallback: content references the issue. Pattern handles four
    # header shapes the pilot has been observed to produce in plan headers:
    #   **Ticket:** mika issue#N    (current `/mika-groom-plan-only` shape)
    #   **Ticket:** mika#N          (older convention)
    #   **Issue:** mika#N           ("Issue" synonym, matches GitHub's UI; mika#1602)
    #   ticket: mika#N              (YAML frontmatter)
    #   issue: mika#N               (YAML frontmatter, "Issue" synonym; mika#1602)
    #
    # mika#1602 (n=3) widened the union to add the `**Issue:**` / `issue:`
    # branches after mika#1600's dev-groom dispatch wrote `**Issue:** mika#1600`
    # and BOTH passes missed (filename had no `-1600-` token AND the header was
    # not `**Ticket:**`). Founding cases for the content-fallback itself were
    # mika#1421 (n=2: mika#1381 + mika#771, both filename-shape gaps).
    #
    # Header-zone scope: the grep is restricted to the first 20 lines of
    # each plan file. The canonical ticket reference always sits in YAML
    # frontmatter or the markdown header above the Problem section.
    # Without this scope, a plan that QUOTES another ticket's `**Ticket:**`
    # line in body prose (e.g. to illustrate a founding incident) would
    # false-positive — observed during the mika#1421 v1 self-test where
    # the #1421 plan quoted mika#771's header on line 49 and matched
    # `ISSUE_NUM=771`. Headers stay in the first 20 lines; bodies don't.
    while IFS= read -r candidate; do
        [ -r "$candidate" ] || continue
        if head -n 20 "$candidate" 2>/dev/null \
            | grep -qE "^(\*\*Ticket:\*\*|\*\*Issue:\*\*|ticket:|issue:)\s+mika[[:space:]]?(issue)?#${ISSUE_NUM}\b"; then
            # mika#3188: the anchored header names THIS issue, so the candidate
            # cannot be refuted — but it can still be a file this groom did not
            # produce. Tier 2 re-scans the whole directory, so without this the
            # file tier 1 just dropped would come straight back.
            if _fip_discard_if_inherited 2 "$candidate"; then
                continue
            fi
            FIND_ISSUE_PLAN_PATH="$candidate"
            printf '%s' "$candidate"
            return 0
        fi
    done < <(find "$WORKTREE_DIR/docs/plans" -name "*-plan.md" -size +500c 2>/dev/null | sort -r)

    # Tier 3: broad issue-number reference in header zone (first 50 lines).
    # Catches plan shapes where the issue number appears in a non-standard
    # format — parenthesized in H1, bare `#N` in summary, YAML `number: N`,
    # etc. Wider zone (50 lines vs tier-2's 20) to cover preamble sections
    # that sit below frontmatter. (mika#1617, N=5 founding incidents.)
    while IFS= read -r candidate; do
        [ -r "$candidate" ] || continue
        if head -n 50 "$candidate" 2>/dev/null \
            | grep -qE "(#${ISSUE_NUM}\b|(issue|ticket|number|id):[[:space:]]*${ISSUE_NUM}\b)"; then
            # mika#2038: tier 3 matches a plan that merely MENTIONS the number
            # anywhere in its first 50 lines — a Problem Frame naming the
            # incident it fixes, a Sources list, a lineage note. Refuting only
            # at tier 1 moved the bug rather than closing it: for ISSUE_NUM=2026
            # tier 1 correctly discarded the April `rand` plan and tier 3 then
            # handed back a plan belonging to mika#2038, so the pilot was still
            # launched on a foreign plan. Same shape for #1383 → the #1685 plan.
            # Tier 2 needs no such guard: it matches an anchored header that
            # names THIS issue, so a candidate it accepts can never be refuted.
            if _plan_header_refutes_issue "$candidate" "$ISSUE_NUM"; then
                claimed=$(_plan_header_claimed_issues "$candidate" | tr '\n' ' ')
                echo "_find_issue_plan: tier 3 discarded ${candidate} — it mentions ${ISSUE_NUM} but its header claims issue ${claimed% }" >&2
                FIND_ISSUE_PLAN_REFUTED="${FIND_ISSUE_PLAN_REFUTED}${FIND_ISSUE_PLAN_REFUTED:+, }${candidate##*/} (claims ${claimed% })"
                continue
            fi
            # mika#3188: third and last gate on the same question — a broad
            # reference is the widest acceptance of the three, so it is also the
            # one most likely to hand back an inherited plan.
            if _fip_discard_if_inherited 3 "$candidate"; then
                continue
            fi
            echo "_find_issue_plan: tier 3 selected ${candidate} (broad issue-number reference in the first 50 lines)" >&2
            FIND_ISSUE_PLAN_PATH="$candidate"
            printf '%s' "$candidate"
            return 0
        fi
    done < <(find "$WORKTREE_DIR/docs/plans" -name "*-plan.md" -size +500c 2>/dev/null | sort -r)

    return 1
}

_arch_ask() {
    # Phase A — architect-call helper. Invokes mika-arch via the CLI with the
    # given skill, delivering plan content via stdin. Returns the full JSON
    # envelope on stdout for the caller to parse `.content` and
    # `.metadata.session_id`.
    #
    # mika#1283: previously passed "@${plan_path}" as the message argument,
    # expecting `mika ask` to expand it to file content. `mika ask` does NOT
    # support `@<path>` expansion (verified 2026-05-25 via direct probe — the
    # literal path string was sent, and mika-arch's `read_agent_file` is
    # scoped to /home/samidarko/.mika/agents/mika-arch/ so worktree paths
    # like /data/workspace/.../docs/plans/...md are unreadable). The
    # architect was reviewing whatever issue-body context was already in
    # session memory, not the plan content. Fix: pipe content via stdin
    # (mika ask "-" reads the message from stdin per `mika ask --help`).
    #
    # Args:
    #   $1: skill name (mika-arch-groom-ticket | mika-arch-second-review)
    #   $2: absolute path to plan file (content piped via stdin)
    #   $3: optional session_id to continue an existing architect session
    local skill="$1" plan_path="$2" session_id="${3:-}"

    [ -n "$skill" ] && [ -n "$plan_path" ] || { echo "_arch_ask: missing skill or plan_path" >&2; return 2; }
    [ -r "$plan_path" ] || { echo "_arch_ask: plan_path not readable: $plan_path" >&2; return 2; }

    # mika#2363: declare the pass this turn executes, and ONLY it.
    #
    # `--enable-skill` used to sit here. It was measured to be abandoned in
    # transit since mika#1727 — `mika ask` is a thin A2A client and the flag
    # configures a local registry that is no longer the execution surface, which
    # `crates/mika-cli/src/commands/ask.rs` says in as many words. So mika-arch's
    # three `always_on` skills were ALL injected on every architect turn: 39 798
    # bytes of prompt, of which ~23.5 KB described two passes this call is not
    # making.
    #
    # `--only-skill` is the half of that missing channel that reaches spirit. It
    # is strictly subtractive — it evicts the sister passes, it cannot activate
    # anything — and the two flags are mutually exclusive by clap, so this is a
    # replacement and not an addition. Nothing is lost by dropping
    # `--enable-skill`: it already did nothing on this path.
    #
    # Only `$skill` is named. The vocabulary of the three architect skills lives
    # in MIKA_ARCH_SKILL_ALLOWLIST (`well_known_agents.rs`) and must not be
    # rewritten in shell, where it would silently drift.
    #
    # Disarming, if B2's tighter suffix-line contract ever bites: delete the two
    # `--only-skill` words below. No binary redeploy, no restart.
    local args=( ask --agent mika-arch --format json --verbose --only-skill "$skill" )
    [ -n "$session_id" ] && args+=( --session-id "$session_id" )
    args+=( - )

    mika "${args[@]}" < "$plan_path"
}

# ===========================================================================
# mika#2278 — a brief killed by a restart is re-sent, not waited on forever
# ===========================================================================
#
# Measured 2026-09-10 on the groom of mika#2276: a `mika-spirit` restart at
# 09:17 CEST killed the first-pass architect turn that had started at 08:39.
# The pass died, the dispatch slot with it, and the operator flow hung 1 h 50
# at an idle prompt until a manual nudge re-sent it — on a fresh session, which
# then completed normally. The autonomous flow has no operator to nudge: it
# just dies in PIPELINE_INCOMPLETE.
#
# Two composed defects made a transport blip cost a whole pass:
#
#  1. **No retry.** Each of the four call sites did `|| { _groom_warn …; return
#     1; }`. A restarting server is the single most obviously transient failure
#     there is, and it cost the pass, the slot, and one point of the re-drive
#     budget — three of which abandon a healthy ticket (mika#2020).
#
#  2. **`2>/dev/null` on all four.** `mika ask` writes its diagnosis to stderr
#     and it was thrown away, so the loop saw exit `1` and nothing else —
#     identical for "the server is restarting" and "that session belongs to
#     another agent". *The only channel carrying the distinction was closed by
#     the caller.*
#
# The second is what made the first non-trivial: one cannot retry judiciously
# without being able to tell transient from definitive. mika#2278 supplies the
# discriminant as a **process exit code** (`75`, `EX_TEMPFAIL`) rather than a
# `grep` on the message, for the reason mika#2179 and mika#2291 already
# settled: an error sentence written for a human must not become a wire format.
#
# Deliberately *not* retried here: a JSON-RPC refusal the server reasoned about
# and answered cleanly, `AGENT_BUSY` (-32000, mika#2163) included. That one
# already waits server-side in a bounded line before refusing, and stacking a
# second retry budget on top of it is the layering the plan's out-of-scope
# section warns against. It exits `1` and is visible as such.

# Where `mika ask`'s stderr from the most recent `_arch_ask_with_retry` is kept.
#
# A side channel is needed because the call sites run the wrapper inside `$( )`,
# so a variable set in there never reaches the caller. Same tmpfile shape and
# same `$$` (stable across subshells) as `_DISPOSITION_FUZZY_FILE` above;
# cleaned up by `_dispatch_lib_exit_trap`.
_ARCH_ASK_STDERR_FILE="${TMPDIR:-/tmp}/.dispatch-lib-arch-ask-stderr-$$"

# The exit code `mika ask` leaves on a transport-class failure.
# Mirrors `remote_ask::EXIT_TRANSPORT_FAILURE`; the Rust side pins the literal.
_ARCH_ASK_RETRYABLE_EXIT=75

# Is the mika#2278 retry armed?
#
# Default armed. `0` / `false` / `no` / `off` (case-insensitive) disarm it,
# restoring the pre-fix behaviour exactly — one attempt, its code propagated
# verbatim — with no binary redeploy. That switch is what makes the operator
# probe below executable: if a retry ever fires on a *contract* error, the
# transport/contract line has leaked and the remedy is to disarm and repair the
# classification, never to tune the budget.
_arch_ask_retry_enabled() {
    local raw="${MIKA_ARCH_ASK_RETRY:-1}"
    case "${raw,,}" in
        0|false|no|off) return 1 ;;
        *) return 0 ;;
    esac
}

# How long to wait before the single retry, in seconds.
#
# A restart is not instantaneous. Retrying within the second would land on the
# same dead port and burn the budget for nothing, so the delay is the thing
# that makes a budget of one sufficient.
#
# House three-tier convention: absent/empty → default; unreadable, `0` or
# negative → default + WARN. `0` does NOT disarm — that is
# `MIKA_ARCH_ASK_RETRY`'s job, and reading a typo'd delay as a disarm would
# silently restore the defect this exists to close.
#
# Bounded above as well, at 300s: the delay holds the groom dispatch slot, and
# an absurd value would immobilise it far longer than the outage it absorbs.
# 300s is already an order of magnitude past any observed restart and still
# well inside the skill's own 600s budget.
_arch_ask_retry_delay_secs() {
    local raw="${MIKA_ARCH_ASK_RETRY_DELAY_SECS:-}"
    if [ -z "$raw" ]; then
        echo 30
        return
    fi
    if ! [[ "$raw" =~ ^-?[0-9]+$ ]] || [ "$raw" -le 0 ] || [ "$raw" -gt 300 ]; then
        echo "WARN: arch_ask_retry_delay_invalid: MIKA_ARCH_ASK_RETRY_DELAY_SECS='${raw}' is not an integer in 1..300 — falling back to 30s" >&2
        echo 30
        return
    fi
    echo "$raw"
}

# The last non-empty line `mika ask` wrote to stderr, or empty.
#
# One line, not the whole capture: the full stderr can carry a dotenvx banner
# and a background-task notice, and the sentence that says what happened is the
# last one. The whole capture has already gone to the dispatch's own stderr.
_arch_ask_last_error() {
    [ -r "$_ARCH_ASK_STDERR_FILE" ] || return 0
    grep -v '^[[:space:]]*$' "$_ARCH_ASK_STDERR_FILE" 2>/dev/null | tail -n 1
}

# The same, rendered for appending to a `_groom_warn` message (R5).
#
# Empty when there is nothing to say, so the WARN never grows a dangling dash.
_arch_ask_error_suffix() {
    local last; last=$(_arch_ask_last_error)
    [ -n "$last" ] && printf ' — %s' "$last"
}

# `_arch_ask` plus one bounded retry on a transport-class failure.
#
# Args: identical to `_arch_ask` ($1 skill, $2 plan path, $3 optional session).
# Stdout: `_arch_ask`'s, verbatim. Exit: the last attempt's, verbatim.
#
# Retries **only** on `75`, never on "anything non-zero". A code we cannot read
# is treated as definitive (mika#2278 D4); the inverse would turn a future
# unforeseen failure mode into a silent retry loop.
#
# On the first pass `$3` is absent, so the retry departs on a fresh session —
# which is exactly the manual gesture that unblocked mika#2276. On passes 2 to 4
# `$3` is carried and the retry keeps it, because `mika-arch-second-review`'s
# continuity contract needs the architect to see its own prior turn. The named
# cost of that: if the killed turn had already persisted its user message, the
# architect sees the same prompt twice. Harmless — it answers the last
# occurrence — but real, and it is why the budget is one and not three.
_arch_ask_with_retry() {
    local skill="$1" plan_path="$2" session_id="${3:-}"
    local out status attempt delay

    for attempt in 1 2; do
        # Capture stderr rather than discarding it (R5), then echo it onward so
        # the dispatch log keeps it too. A retry overwrites the capture with its
        # own attempt's stderr, which is the one the failure WARN describes; the
        # earlier attempt has already reached the log by then.
        if out=$(_arch_ask "$skill" "$plan_path" "$session_id" 2>"$_ARCH_ASK_STDERR_FILE"); then
            status=0
        else
            status=$?
        fi
        [ -s "$_ARCH_ASK_STDERR_FILE" ] && cat "$_ARCH_ASK_STDERR_FILE" >&2

        [ "$status" -eq "$_ARCH_ASK_RETRYABLE_EXIT" ] || break
        [ "$attempt" -eq 1 ] || break
        _arch_ask_retry_enabled || {
            echo "INFO: arch_ask_retry_disarmed: skill=$skill exit=$status — MIKA_ARCH_ASK_RETRY is off, propagating" >&2
            break
        }

        delay=$(_arch_ask_retry_delay_secs)
        echo "INFO: arch_ask_retry: skill=$skill attempt=$attempt delay_secs=$delay reason=transport — $(_arch_ask_last_error)" >&2
        sleep "$delay"
    done

    if [ "$status" -eq "$_ARCH_ASK_RETRYABLE_EXIT" ] && [ "$attempt" -gt 1 ]; then
        echo "WARN: arch_ask_retry_exhausted: skill=$skill — the single retry was spent and the pass is lost anyway$(_arch_ask_error_suffix)" >&2
    fi

    printf '%s' "$out"
    return "$status"
}

# Module-global flag: set to 1 when tier-2 fuzzy matching fires, 0 otherwise.
# Read by _iterate_groom_loop to annotate trail entries with "(fuzzy)".
# Side-channel design per mika#1272 rev 2 — parser stdout stays clean.
#
# Implementation note: bash subshells ($(...)) cannot set parent variables, so
# we use a tmpfile to communicate the flag across the subshell boundary. The
# tmpfile path is set once at module load and cleaned up by callers' EXIT traps
# (dispatch-lib already installs one). Functions write "1" or "0" to the file;
# callers read it after the $(...) returns.
_DISPOSITION_FUZZY=0
_DISPOSITION_FUZZY_FILE="${TMPDIR:-/tmp}/.dispatch-lib-fuzzy-$$"

# Second canal de franchissement de sous-shell, de la même nature et pour la
# même raison (mika#2194, vol 5). L'enveloppe de `_parse_disposition` /
# `_parse_verdict` **est** le sous-shell : les trois appelants de production
# capturent en `$(...)`, donc une globale qu'elle poserait mourrait avec elle.
# Le refus d'un code `≥2` (« je n'ai pas pu regarder ») emprunte donc le canal
# du booléen fuzzy — un fichier porté par `$$`, lu depuis le shell principal par
# `_annex_arch_disposition_refusal` au moment du callback.
#
# Le nettoyage n'est pas de l'hygiène, c'est une condition de justesse : un
# résidu lu par un `$$` recyclé annoncerait un refus qui n'a pas eu lieu. Il
# entre donc dans le trap `EXIT` de `_dispatch_lib_exit_trap`, à côté de son
# jumeau. La phase 4 retirera les deux ensemble.
_ARCH_DISPOSITION_REFUSAL_FILE="${TMPDIR:-/tmp}/.dispatch-lib-arch-refusal-$$"
# Vidé AU CHARGEMENT aussi, pas seulement par le trap : un processus tué sans
# trap (SIGKILL, OOM) laisse son fichier, et le `$$` recyclé d'un dispatch
# ultérieur l'annexerait comme son propre refus. La bibliothèque est sourcée une
# fois par handler, en tête : ce `rm` ne peut effacer que le résidu d'un autre
# processus, jamais un refus du dispatch en cours.
rm -f "$_ARCH_DISPOSITION_REFUSAL_FILE" 2>/dev/null || true

_disposition_was_fuzzy() {
    # Returns 0 (true) if the last _parse_disposition/_parse_verdict call used
    # tier-2 fuzzy matching; 1 (false) otherwise. Reads the tmpfile side-channel.
    [ -f "$_DISPOSITION_FUZZY_FILE" ] && [ "$(cat "$_DISPOSITION_FUZZY_FILE" 2>/dev/null)" = "1" ]
}

_arch_disposition_refused() {
    # Vrai si le DERNIER appel à `_parse_disposition` / `_parse_verdict` a refusé
    # de regarder la réponse (mika#2996). Jumeau de `_disposition_was_fuzzy` :
    # même canal, même raison de sous-shell.
    #
    # `-s` et non `-f` : un fichier vide n'est pas un refus. Les deux enveloppes
    # le vident en tête, donc l'absence ET le vide disent « cet appel n'a pas
    # refusé » — mika#2331, absent n'est pas zéro, et ici les deux lectures
    # doivent coïncider parce que le canal a deux états d'effacement.
    [ -s "${_ARCH_DISPOSITION_REFUSAL_FILE:-}" ]
}

# _engine_escalation_line — Tier 0b recognizer (mika#2338).
#
# Since mika#2338 the engine no longer withholds an unattested disposition into
# the tier-0 marker: it rewrites the response into a terminal ESCALATE preceded
# by a finding line of FIXED shape,
#     F<n>: (BLOCKING) [mika-engine] review-anchor: attestation withheld … anchors_found=… miss_reason=…
# This helper prints the first such line, or nothing. The shape is matched at the
# START OF A LINE and in full: `[mika-engine]` alone is not the signal — every
# corrective re-prompt begins with it, the model relays it in its session and the
# arch prompts teach it, so an echo in prose is an ordinary shape. Only the line
# the engine composes counts. The literal fragment must stay in sync with
# REVIEW_ANCHOR_ENGINE_FINDING_MARKER in crates/mika-agent/src/agent_loop/mod.rs
# (test-dispatch-lib.sh compares the two).
_engine_escalation_line() {
    # stdin → first engine escalation line on stdout (or nothing).
    grep -m1 -E '^[[:space:]]*F[0-9]+: \(BLOCKING\) \[mika-engine\] review-anchor:' 2>/dev/null || true
}

# ─── Les cinq tiers sont partis dans le moteur (mika#2194, vol 5) ────────────
#
# `_parse_disposition` et `_parse_verdict` ne décident plus rien. Elles écrivent
# la réponse de l'architecte dans un fichier, appellent `mika arch-disposition`
# et rendent ce que le moteur a lu. Les cinq tiers — marqueur retenu (mika#2037),
# escalade du moteur (mika#2338), `Disposition:`/`Verdict:` littéral, tolérance de
# reprise de session (mika#1421 v3 et son miroir), paraphrase — vivent désormais
# dans `crates/mika-agent/src/arch_disposition.rs`, dans cet ordre.
# `crates/mika-cli/src/commands/arch_disposition.rs` n'est que le canal : il lit
# le fichier, appelle `decide` et formate deux lignes.
#
# **Le corps passe par un FICHIER, jamais par argv.** C'est la classe de panne
# cpp#157 (portée des guillemets) : une réponse d'architecte contient des
# apostrophes, des backticks, des `>` et des sauts de ligne. `--response-file`
# est la seule forme qui ne dépende pas de la citation.
#
# **Les deux enveloppes rendent 0 sur TOUS les chemins** — divergence délibérée
# avec le pseudo-code du plan, qui proposait `return 1` sur un UNPARSED et
# `return rc` sur un refus. Mesuré : les trois appelants de production capturent
# en `$(...)` nu sous un `set -e` vivant (les trois sites de `_iterate_groom_loop`
# — première passe, seconde passe, seconde passe après itération), et le chemin
# UNPARSED *est* le chemin de reprise (mika#1823, mika#2641) — un `return 1` y
# tuerait le handler au lieu de le faire réessayer, ce que l'AC2 interdit. Un
# `return rc` serait pire encore : le trap `EXIT` délivre son propre callback et
# n'appelle jamais l'annexe, donc l'avortement produirait un
# « HANDLER CRASH (exit code 2) » SANS le refus nommé que l'AC3 exige. Le refus
# emprunte donc le canal fichier, comme son précédent `plan-callout`.
#
# Rien ne se replie sur du bash : un repli serait une seconde implémentation
# (§ 2 de la doctrine). Un moteur absent est un refus nommé, pas une décision.
#
# **Chaque corps contient le littéral `arch-disposition` exactement une fois**,
# et c'est contraint de l'extérieur : la sentinelle de bascule de
# `test-dispatch-lib.sh` compte
#     { declare -f _parse_disposition; declare -f _parse_verdict; } | grep -c 'arch-disposition'
# et l'attend à 2. `declare -f` efface les commentaires, donc seule l'invocation
# réelle compte — c'est ce qui rend la sentinelle non vide. Le gabarit du
# `mktemp` dit donc `mika-arch-dispo`, abrégé exprès : l'allonger ajouterait une
# seconde ligne porteuse du motif par corps et ferait rougir la sentinelle sur un
# renommage cosmétique. Si l'un des deux corps doit porter le littéral deux fois,
# c'est l'assertion qu'il faut déplacer, pas le gabarit qu'il faut raccourcir
# encore.

_arch_disposition_refuse() {
    # Enregistre un motif de refus (code `≥2` : « je n'ai pas pu regarder ») sur
    # stderr et dans le canal fichier, d'où `_annex_arch_disposition_refusal` le
    # reprendra au moment du callback. Facteur commun aux deux enveloppes —
    # délibérément hors de leur corps, puisque `declare -f` ne la verra pas et
    # que la sentinelle de bascule compte l'invocation littérale, pas le préfixe.
    echo "dispatch-lib: REFUSED (arch-disposition, mika#2194) $1" >&2
    printf '%s' "$1" > "$_ARCH_DISPOSITION_REFUSAL_FILE" 2>/dev/null || true
}

_parse_disposition() {
    # Première passe. Lit la réponse de l'architecte sur stdin, rend
    # READY|ITERATE|ESCALATE sur stdout (ou rien si aucun jeton).
    #
    # Écrit "1" dans $_DISPOSITION_FUZZY_FILE quand le moteur dit avoir décidé au
    # tier 2, "0" sinon — le `printf '0'` de tête reste, car un résidu du tour
    # précédent ferait mentir `_disposition_was_fuzzy` sur une réponse franche.
    printf '0' > "$_DISPOSITION_FUZZY_FILE"
    # Un refus est par APPEL, pas par processus (mika#2996). Sans cette remise à
    # zéro, `_arch_disposition_refused` dirait « cet appel a refusé » sur la foi
    # du précédent, et le garde des trois sites arrêterait le groom sur un refus
    # déjà traité. Le `rm` est en tête, AVANT le `mktemp`, pour que les deux
    # chemins de refus de l'enveloppe le trouvent vide.
    rm -f "$_ARCH_DISPOSITION_REFUSAL_FILE" 2>/dev/null || true
    local tmp out token tier rc=0
    tmp=$(mktemp "${TMPDIR:-/tmp}/mika-arch-dispo.XXXXXX") || {
        _arch_disposition_refuse "response_file_unwritable: mktemp a échoué (_parse_disposition)"
        return 0
    }
    cat > "$tmp" || {
        rm -f "$tmp"
        _arch_disposition_refuse "response_file_unwritable: écriture impossible dans $tmp (_parse_disposition)"
        return 0
    }
    # stderr n'est PAS redirigé : la note du tier 2 — « (matched: '…') » — est
    # lue par la suite de tests et par les logs de dispatch.
    out=$(mika arch-disposition --pass first --response-file "$tmp") || rc=$?
    rm -f "$tmp"
    case "$rc" in
    0)
        token=$(printf '%s\n' "$out" | sed -n '1p')
        tier=$(printf '%s\n' "$out" | sed -n '2p')
        if [ "$tier" = "2" ]; then
            printf '1' > "$_DISPOSITION_FUZZY_FILE"
        fi
        printf '%s\n' "$token"
        ;;
    1)
        # UNPARSED. Rien sur stdout : les appelants lisent la capture vide et
        # relancent (mika#1823). Surtout pas de `return 1` — voir le bloc ci-dessus.
        : ;;
    *)
        _arch_disposition_refuse "subcommand_error: la sous-commande (passe first) a rendu $rc (_parse_disposition)"
        ;;
    esac
    return 0
}

_parse_verdict() {
    # Seconde passe. Lit la réponse de l'architecte sur stdin, rend
    # GROOMED|ESCALATE sur stdout (ou rien si aucun jeton).
    #
    # Même forme que `_parse_disposition`, à la passe près. L'asymétrie qui
    # compte — pas de bras `ITERATE` au tier 1b, parce que la spec interdit une
    # troisième passe (§ 4.5 / R11) — est portée par le moteur, qui la tient par
    # type plutôt que par l'absence d'un `case`.
    printf '0' > "$_DISPOSITION_FUZZY_FILE"
    # Remise à zéro par appel — même raison qu'au-dessus (mika#2996).
    rm -f "$_ARCH_DISPOSITION_REFUSAL_FILE" 2>/dev/null || true
    local tmp out token tier rc=0
    tmp=$(mktemp "${TMPDIR:-/tmp}/mika-arch-dispo.XXXXXX") || {
        _arch_disposition_refuse "response_file_unwritable: mktemp a échoué (_parse_verdict)"
        return 0
    }
    cat > "$tmp" || {
        rm -f "$tmp"
        _arch_disposition_refuse "response_file_unwritable: écriture impossible dans $tmp (_parse_verdict)"
        return 0
    }
    out=$(mika arch-disposition --pass second --response-file "$tmp") || rc=$?
    rm -f "$tmp"
    case "$rc" in
    0)
        token=$(printf '%s\n' "$out" | sed -n '1p')
        tier=$(printf '%s\n' "$out" | sed -n '2p')
        if [ "$tier" = "2" ]; then
            printf '1' > "$_DISPOSITION_FUZZY_FILE"
        fi
        printf '%s\n' "$token"
        ;;
    1)
        # UNPARSED — chemin de reprise de la seconde passe (mika#2641).
        : ;;
    *)
        _arch_disposition_refuse "subcommand_error: la sous-commande (passe second) a rendu $rc (_parse_verdict)"
        ;;
    esac
    return 0
}

_trail_append() {
    # Phase C — verdict-trail capture. Appends a single line to
    # $WORKTREE_DIR/.claude/groom-verdict-trail.log capturing one architect
    # call's metadata. Used by the eventual canonical-callout writer to render
    # the Grooming history field.
    #
    # Args: $1 = skill (groom-ticket | second-review), $2 = session_id,
    #       $3 = disposition (READY|ITERATE|ESCALATE) or verdict (GROOMED|ESCALATE)
    local skill="$1" session_id="$2" outcome="$3"
    [ -n "$WORKTREE_DIR" ] && [ -d "$WORKTREE_DIR" ] || return 0
    local trail_dir="$WORKTREE_DIR/.claude"
    mkdir -p "$trail_dir" 2>/dev/null
    local trail_file="$trail_dir/groom-verdict-trail.log"
    printf '%s\t%s\t%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$skill" "$session_id" "$outcome" >> "$trail_file"
}

_trail_read() {
    # Phase C — verdict-trail reader. Emits the trail entries as TSV on stdout.
    # Caller composes the Grooming history line from these entries.
    [ -n "$WORKTREE_DIR" ] && [ -d "$WORKTREE_DIR" ] || return 0
    local trail_file="$WORKTREE_DIR/.claude/groom-verdict-trail.log"
    [ -r "$trail_file" ] && cat "$trail_file"
}

# mika#2077 — la halte de la session de REVISE, sur UNE SEULE LIGNE.
#
# LE DÉFAUT QU'ELLE FERME. `_launch_revise_pilot` n'avait qu'un prédicat — le
# sha256 du plan — et une seule phrase pour trois causes : un modèle qui a
# conclu sans rien changer, une session tuée par un garde-fou, un pilote jamais
# lancé. La garantie d'honnêteté de terminaison que PR#2028 a posée s'arrêtait
# au pilote principal ; R5 du plan de mika#1772 l'avait borné là et consigné le
# reste comme trou. Ici, un kill était rapporté comme un refus du modèle.
#
# CONTRAINTE (i) — AUCUNE ÉCRITURE DANS LES GLOBALES DE SESSION. `_resolve_halt_subtype`
# ne prend pas d'argument : il LIT des globales qui portent la session du pilote
# PRINCIPAL, et ces globales ont des lecteurs EN AVAL de `_iterate_groom_loop` —
# `_signal_rescue_into_open_pr` écrit `- Session pilote : <SESSION_ID>` dans un
# commentaire de PR, et les deux `_escalate_groom` du bras ITERATE tirent APRÈS
# ce lancement-ci. Un `SESSION_ID` écrasé ferait poster la session du revise
# comme provenance des commits du filet. D'où DEUX protections superposées :
#   * cette fonction est appelée en SUBSTITUTION DE COMMANDE (un sous-shell), et
#   * les entrées sont des `local` du cadre, donc la portée dynamique les rend
#     visibles au résolveur sans qu'aucune globale soit touchée, même si un
#     futur appelant l'invoquait comme une commande.
#
# CONTRAINTE (i-bis) — LE MÉMO S'HÉRITE, ET C'EST LE PIÈGE INVERSE.
# `_resolve_halt_subtype` est mémoïsé et son garde est `+x` : une résolution vide
# EST une résolution. Un sous-shell hérite de ce mémo, posé par le post-flight du
# pilote principal. Sans le `unset` ci-dessous, cette fonction rendrait la halte
# du pilote PRINCIPAL comme halte du pilote de revise — une fausse attribution
# PIRE que celle d'avant, parce qu'elle est précise, donc crédible. Le `unset`
# n'est pas une hygiène, c'est la correction ; V13 vérifie qu'en l'ôtant la
# mesure rougit. Pour la même raison `STDERR_FILE` et `LOG_ID` sont reliés aux
# fichiers du REVISE : sans quoi le repli par scrape de la ligne `[guardrail]`
# lirait le stderr du pilote principal.
#
# `local` SUR LE MÉMO : JAMAIS. En bash, `unset` sur une variable déclarée
# `local` dans le même cadre retire la locale et RÉVÈLE la globale héritée —
# c'est-à-dire exactement la valeur du pilote principal qu'on veut neutraliser.
# Le sous-shell de la substitution est ce qui contient l'`unset` ; la portée
# locale le retournerait contre lui-même.
#
# AUCUNE TABLE N'EST RECOPIÉE. Le vocabulaire de halte garde son site de vérité
# unique (`_halt_family`), lu par appel. Ce qui est réutilisé est la
# CLASSIFICATION, pas la PRÉSENTATION : la sortie de `_classify_terminated_session`
# est un bloc multi-ligne ouvert par le marqueur retryable, donc inutilisable
# pour ce consommateur-ci (voir `_publish_revise_diagnosis`).
#
# Args: $1 = subtype, $2 = termination_reason, $3 = api_error_status,
#       $4 = stderr file OF THE REVISE SESSION, $5 = its log id
# Prints: one line naming subtype, detail, halt class and hint.
_classify_revise_halt() {
    # Les cinq entrées du résolveur, en `local` — voir la contrainte (i).
    local SUBTYPE="${1:-}" TERMINATION_REASON="${2:-}" API_ERROR_STATUS="${3:-}" \
        STDERR_FILE="${4:-}" LOG_ID="${5:-}"
    # Contrainte (i-bis). Non `local`, délibérément : voir l'en-tête.
    unset _HALT_SUBTYPE_RESOLVED _HALT_GUARDRAIL_LINE
    _resolve_halt_subtype

    local _rv_subtype="${_HALT_SUBTYPE_RESOLVED:-}"
    local _rv_row _rv_rest _rv_family _rv_hint
    _rv_row=$(_halt_family "$_rv_subtype")
    _rv_family="${_rv_row%%|*}"
    _rv_rest="${_rv_row#*|}"
    _rv_hint="${_rv_rest%%|*}"

    # Une résolution vide EST une résolution, et elle se dit. Le repli de
    # `_resolve_halt_subtype` est fail-open (« stderr only enriches ») : la
    # distinction `terminated` / conclu vient du `status`, jamais d'ici, donc un
    # stderr muet dégrade le texte et ne perd pas le verdict.
    local _rv_named="$_rv_subtype"
    [ -n "$_rv_named" ] || _rv_named="cause not recorded (no subtype on the result, no guardrail line in its stderr)"

    # La classe est nommée en MINUSCULES et en milieu de ligne. `Halt class:` est
    # lu ANCRÉ par `line_value` (evaluator.rs:357-363, `starts_with` par ligne),
    # donc une mention en milieu de ligne y est inerte ; elle est quand même
    # mise en minuscules pour qu'aucun futur lecteur non ancré n'ait de prise.
    # CE QUE CETTE FONCTION NE DIT PAS : ce que la halte implique pour le PLAN.
    # Les deux appelants en tirent des conclusions opposées — plan inchangé
    # (« tué, donc pas révisé ») et plan changé malgré la halte (R7) — donc la
    # phrase de conséquence appartient au site, pas à la table. L'y mettre
    # rendrait l'un des deux messages faux au mot près.
    printf '%s' "the revise session was HALTED, not concluded: subtype ${_rv_named}${API_ERROR_STATUS:+ (HTTP ${API_ERROR_STATUS})}${TERMINATION_REASON:+ — ${TERMINATION_REASON}}; halt class ${_rv_family}, hint ${_rv_hint} (${_rv_hint:+$(_halt_hint_meaning "$_rv_hint")})"
}

# mika#2077 — l'unique écrivain de `REVISE_PILOT_HALT_DIAGNOSIS`, et le seul
# endroit où les deux propriétés de correction du diagnostic sont tenues.
#
# UNE SEULE LIGNE, PAR CORRECTION ET NON PAR STYLE. Le diagnostic finit dans
# `GROOM_LOOP_FAILURE_REASON`, que `dispatch_claude_pilot` interpole dans un
# REMPLACEMENT `sed` (`s/Outcome: .*/…/`). L'échappement de ce site couvre `\`,
# `/` et `&` — PAS le saut de ligne. Un motif multi-ligne donne
# `unterminated 's' command`, `sed` n'écrit rien, la substitution de commande
# rend une chaîne vide et TOUT le corps du `RESULT` est perdu, pilote compris.
# Deux des quatre sources de ce texte sont nativement multi-ligne :
# `$_PILOT_SANDBOX_REFUSAL` (motif + remède) et `termination_reason`, qui vient
# d'un producteur amont que personne ici ne contrôle.
#
# ET SANS LE MARQUEUR RETRYABLE. `evaluator.rs:305` lit `PIPELINE FAILURE:` en
# `contains`, NON ancré — la forme que le vol 2 de ce même parapluie vient de
# fermer sur le chemin GROOMED. La tête est donc démotée plutôt que supprimée :
# même doctrine, le diagnostic reste entier.
_publish_revise_diagnosis() {
    REVISE_PILOT_HALT_DIAGNOSIS=$(printf '%s' "$1" \
        | tr '\n\r\t' '   ' \
        | sed 's/PIPELINE FAILURE:/pipeline failure (demoted, mika#2077):/g' \
        | sed 's/  */ /g; s/^ *//; s/ *$//')
}

_launch_revise_pilot() {
    # Phase D companion (mika#1271) — launch claude-pilot for content-only plan
    # revision against architect findings. Entry command: /mika-revise-plan
    # (slash command at mika-platform/.claude/commands/mika-revise-plan.md,
    # copied into the worktree by _set_up_worktree at task start).
    #
    # The pilot reads findings, revises the plan on disk in-place, exits. We
    # detect revision via sha256 of the plan file before-and-after. Identical
    # content = "no revision happened" = caller falls through.
    #
    # Args: $1 = absolute path to findings file — le findings-file de PREMIÈRE
    #            passe (`$WORKTREE_DIR/.iterate/findings-1.md`, écrit par
    #            `_iterate_groom_loop` depuis la sortie architecte). C'est la
    #            source UNIQUE du premier terme du prédicat mika#2306 ci-dessous.
    # Returns: 0 if plan content changed, 1 otherwise (missing args, no plan
    #          found, pilot failed to revise).

    # mika#2306 — compteur de garde du rattrapage Fire-Disposition, remis à zéro
    # à CHAQUE entrée. Global à dessein (pas de `local`) : la terminaison doit
    # être lisible sans dérouler le flot de contrôle, et le test T10 la lit.
    _FD_REVISE_RETRIED=0

    # mika#2636 — compteur jumeau pour le rattrapage de taille. Compteur PROPRE
    # et non partagé : les deux rattrapages peuvent légitimement tirer dans la
    # même invocation (findings réclamant les deux sections), chacun borné à un.
    # Un compteur commun ferait du premier un désarmement silencieux du second.
    _PLAN_SIZE_REVISE_RETRIED=0

    # mika#2077 — le diagnostic d'échec de CE lancement, remis à zéro à chaque
    # entrée (même doctrine que les deux compteurs ci-dessus : la terminaison se
    # lit sans dérouler le flot de contrôle). Globale à dessein. Elle est posée
    # sur CHACUN des `return 1`, les quatre gardes d'entrée comprises — qui
    # sortaient jusqu'ici sans rien publier, donc l'appelant n'avait que sa
    # propre phrase de contenu à offrir à l'opérateur. Un `return 0` la laisse
    # vide : c'est un diagnostic d'ÉCHEC, et un vide est lisible comme tel.
    REVISE_PILOT_HALT_DIAGNOSIS=""

    local findings_file="$1"
    [ -r "$findings_file" ] || {
        _publish_revise_diagnosis "the revise pilot was never launched: its findings file is not readable ($findings_file). Nothing about the plan or the model can be concluded from this."
        echo "WARN: _launch_revise_pilot: $REVISE_PILOT_HALT_DIAGNOSIS" >&2
        return 1
    }
    [ -n "$WORKTREE_DIR" ] && [ -d "$WORKTREE_DIR" ] || {
        _publish_revise_diagnosis "the revise pilot was never launched: WORKTREE_DIR is unset or not a directory. Nothing about the plan or the model can be concluded from this."
        echo "WARN: _launch_revise_pilot: $REVISE_PILOT_HALT_DIAGNOSIS" >&2; return 1; }
    [ -n "$ISSUE_NUM" ] || {
        _publish_revise_diagnosis "the revise pilot was never launched: ISSUE_NUM is unset, so no plan could be located. Nothing about the plan or the model can be concluded from this."
        echo "WARN: _launch_revise_pilot: $REVISE_PILOT_HALT_DIAGNOSIS" >&2; return 1; }

    # Locate the plan file via _find_issue_plan (mika#1421 — filename pattern
    # with content-fallback for date-prefix slug-tail filenames).
    local plan_path
    plan_path=$(_find_issue_plan) || {
        _publish_revise_diagnosis "the revise pilot was never launched: no plan file was found for $REPO#$ISSUE_NUM. Nothing about the plan or the model can be concluded from this."
        echo "WARN: _launch_revise_pilot: $REVISE_PILOT_HALT_DIAGNOSIS" >&2; return 1; }

    # sha256 before revise (detection mechanism; mtime is too coarse).
    local pre_hash; pre_hash=$(sha256sum "$plan_path" | cut -d' ' -f1)

    # Distinct sub-session log id for the revise pilot.
    local revise_log_id="${LOG_ID}-revise-$(date +%s)"
    local revise_stdout; revise_stdout=$(mktemp /tmp/revise-stdout-XXXXXX)
    local revise_stderr; revise_stderr=$(mktemp /tmp/revise-stderr-XXXXXX)

    echo "_launch_revise_pilot: launching (log $revise_log_id) for $REPO#$ISSUE_NUM with $(basename "$findings_file")" >&2
    set +e
    # CWD_ARGS is intentionally word-split (multiple flags)
    # shellcheck disable=SC2086
    _pilot_log_dir; _pilot_max_turns "${LABELS:-}"; _run_pilot_sandboxed claude-pilot --verbose --log-dir "$_PILOT_LOG_DIR" --task-id "$revise_log_id" \
        ${_PILOT_MAX_TURNS:+--max-turns $_PILOT_MAX_TURNS} \
        --command "/mika-revise-plan" $CWD_ARGS \
        -- "@${findings_file}" \
        >"$revise_stdout" 2>"$revise_stderr"
    local revise_exit=$?
    set -e

    # sha256 after revise
    local post_hash; post_hash=$(sha256sum "$plan_path" | cut -d' ' -f1)

    # mika#2077 — LIRE la sortie du pilote AVANT de la détruire. Les deux
    # captures `mktemp` ci-dessus étaient supprimées sans avoir jamais été
    # ouvertes, et le sha256 du plan était le SEUL prédicat : trois populations
    # — le modèle a conclu sans rien changer, la session a été tuée, le pilote
    # n'a jamais existé — rendues par une phrase unique qui n'est vraie que de
    # la première.
    #
    # LA FORME EST CELLE DU POST-FLIGHT PRINCIPAL (`:5473-5474`), délibérément
    # recopiée et non factorisée : factoriser toucherait la seule garantie
    # d'honnêteté de terminaison que ce vol ne doit pas déranger. La duplication
    # est ÉPINGLÉE à la place — une assertion exige que les deux sites portent
    # la forme identique, donc une dérive rougit au lieu de vieillir. Le `grep`
    # est nécessaire : `--verbose` fait précéder le résultat structuré de lignes
    # de trace, donc `jq` sur le fichier entier échouerait.
    local revise_raw revise_json
    revise_raw=$(cat "$revise_stdout" 2>/dev/null)
    revise_json=$(printf '%s\n' "$revise_raw" | grep -m1 '^{' || true)

    local revise_status revise_subtype revise_reason revise_api_status
    local revise_session revise_turns revise_duration
    revise_status=$(printf '%s\n' "$revise_json" | jq -r '.status // empty' 2>/dev/null)
    revise_subtype=$(printf '%s\n' "$revise_json" | jq -r '.subtype // empty' 2>/dev/null)
    revise_reason=$(printf '%s\n' "$revise_json" | jq -r '.termination_reason // empty' 2>/dev/null)
    revise_api_status=$(printf '%s\n' "$revise_json" | jq -r '.api_error_status // empty' 2>/dev/null)
    revise_session=$(printf '%s\n' "$revise_json" | jq -r '.session_id // empty' 2>/dev/null)
    revise_turns=$(printf '%s\n' "$revise_json" | jq -r '.turns // empty' 2>/dev/null)
    revise_duration=$(printf '%s\n' "$revise_json" | jq -r '.duration_ms // empty' 2>/dev/null)

    # Toutes des `local` — contrainte (i). Les globales homonymes portent la
    # session du pilote PRINCIPAL et ont des lecteurs en aval de
    # `_iterate_groom_loop` ; voir l'en-tête de `_classify_revise_halt`.
    local revise_provenance=""
    [ -n "$revise_session" ] && revise_provenance=" [revise session ${revise_session}${revise_turns:+, ${revise_turns} turns}${revise_duration:+, ${revise_duration}ms}]"

    if [ "$pre_hash" != "$post_hash" ]; then
        # mika#2077 (R7) — une session tuée QUI A QUAND MÊME ÉCRIT le plan est
        # l'analogue du `_terminated_with_work` principal (`:5613-5622`) : le
        # fait se dit, et rien d'autre ne change. `return 0`, la boucle enchaîne
        # sur la seconde passe. Le plan a été révisé par une session incomplète
        # — c'est un fait à dire au second relecteur, pas une porte à fermer.
        # La ligne part sur stderr AVANT le `rm -f`, parce que la
        # classification a besoin du stderr du revise (et de lui seul).
        if [ "$revise_status" = "terminated" ]; then
            echo "WARN: _launch_revise_pilot: the plan WAS revised, but $(_classify_revise_halt "$revise_subtype" "$revise_reason" "$revise_api_status" "$revise_stderr" "$revise_log_id") — the second pass will read a plan written by an incomplete session.${revise_provenance}" >&2
        fi
        rm -f "$revise_stdout" "$revise_stderr"
        echo "_launch_revise_pilot: plan revised (sha changed from ${pre_hash:0:12} to ${post_hash:0:12})" >&2
        _fd_retry_if_section_still_missing "$findings_file" "$plan_path"
        # mika#2636 — second rattrapage, à la suite du premier. L'ORDRE est
        # arbitraire et FIGÉ (S15) pour que la composition soit reproductible :
        # des findings réclamant les deux sections produisent deux relances, et
        # jusqu'à deux pilotes de revise supplémentaires sur un plan qui ignore
        # deux sections. Coût acceptable — chacun est borné à un, et
        # l'alternative est un ESCALATE sans recours — et NOMMÉ plutôt que
        # découvert.
        _plan_size_retry_if_section_still_missing "$findings_file" "$plan_path"
        return 0
    fi

    # mika#2077 — LES TROIS POPULATIONS, séparées. Le sha256 n'a pas bougé ;
    # reste à dire POURQUOI, et les trois réponses envoient l'opérateur à trois
    # endroits différents. L'ordre des bras est celui de la certitude
    # décroissante : un `exit 78` est un fait du substrat, un `terminated` est
    # un fait du résultat structuré, le reste est le résidu — et c'est seulement
    # sur ce résidu que la phrase d'origine est vraie.
    local revise_diag
    if [ "$revise_exit" -eq 78 ]; then
        # `_run_pilot_sandboxed` a refusé de construire le sandbox : AUCUN
        # processus pilote n'a existé. Le motif est déjà composé, remède inclus,
        # par les trois sites de `_PILOT_SANDBOX_REFUSAL` (`:2584`, `:2594`,
        # `:2636`) ; il est multi-ligne, et c'est `_publish_revise_diagnosis`
        # qui tient la propriété « une seule ligne ».
        revise_diag="the revise pilot was NEVER LAUNCHED — containment refusal (exit 78), so the plan is unchanged for a reason that is neither the plan's nor the model's: ${_PILOT_SANDBOX_REFUSAL:-the sandbox could not be built safely; see the revise stderr log}"
    elif [ "$revise_status" = "terminated" ]; then
        # L'appel est en SUBSTITUTION DE COMMANDE — contrainte (i) : c'est le
        # sous-shell qui contient le `unset` du mémo et les liaisons des cinq
        # entrées du résolveur. Et il tire AVANT le `rm -f` ci-dessous, parce
        # que le repli par scrape de la ligne `[guardrail]` a besoin du stderr
        # du revise, qui est ce fichier-là et pas un autre.
        revise_diag="$(_classify_revise_halt "$revise_subtype" "$revise_reason" "$revise_api_status" "$revise_stderr" "$revise_log_id") — the plan was NOT revised because the session was KILLED, not because the model declined to revise it. Read the revise log, not the architect findings."
    else
        # Le résidu, et la seule population dont la phrase d'origine était
        # vraie. Elle est gardée MOT POUR MOT, parce que c'est ici qu'elle
        # devient enfin une affirmation de contenu exacte : la session a conclu,
        # et elle a laissé le plan identique à l'octet.
        revise_diag="plan unchanged after revise pilot (exit=$revise_exit, status=${revise_status:-none}): the session CONCLUDED and left $plan_path byte-identical, so the model did decline to revise it. The architect findings and the plan are where to look."
    fi

    rm -f "$revise_stdout" "$revise_stderr"
    _publish_revise_diagnosis "${revise_diag}${revise_provenance}"
    echo "WARN: _launch_revise_pilot: $REVISE_PILOT_HALT_DIAGNOSIS" >&2
    return 1
}

# mika#2306 — le rattrapage Fire-Disposition, greffé sur la branche `sha256`
# RÉUSSIE de `_launch_revise_pilot`.
#
# Le défaut qu'il ferme : le critère de convergence du revise est « le contenu a
# changé », jamais « le finding a été traité ». Un revise qui corrige une virgule
# sans ajouter la section réclamée est, pour la boucle, indistinguable d'un
# revise réussi ; elle enchaîne sur le second passage, qui ESCALATE, et l'unique
# itération a été dépensée pour rien.
#
# Le prédicat est une CONJONCTION DE DEUX `grep`, jamais un jugement :
#   1. l'architecte a réclamé la section ⇔ le findings-file de PREMIÈRE PASSE
#      contient la chaîne `Fire-Disposition` (le vocabulaire imposé par son
#      propre gate) ;
#   2. la section est absente ⇔ le plan révisé ne porte pas de titre
#      `Fire-Disposition`, numéroté ou non (`$_FD_HEADING_RE`, mika#2544).
#
# La SOURCE du premier terme est portante, pas un détail de rédaction. C'est
# `$1` — le findings-file de première passe reçu par `_launch_revise_pilot`. Le
# findings ciblé que cette fonction écrit elle-même (`findings-1-fd.md`) est
# INTERDIT comme source : il contient nécessairement la chaîne `Fire-Disposition`
# puisque c'est son objet, donc un prédicat qui le relirait serait vrai par
# construction — la garde relancerait même quand l'architecte n'a rien demandé,
# et le test de relance-unique resterait vert sur une garde qui ne regarde plus
# la sortie architecte. Le compteur casserait la boucle infinie ; il ne rendrait
# pas le défaut visible. Même raison pour l'absence de récursion sur
# `_launch_revise_pilot` : elle ferait de `findings-1-fd.md` le `$1` du second
# tour, c'est-à-dire exactement la confusion de source interdite.
#
# Si l'un des deux termes est faux, RIEN ne se passe : comportement d'avant le
# correctif, bit pour bit. Un plan sans détecteur ne paie rien, un revise qui a
# fait son travail ne paie rien. Un findings-file illisible sort le dispatch de
# la population plutôt que de l'y faire entrer.
#
# Le BUDGET ARCHITECTE est inchangé : aucun appel `_arch_ask` sur ce chemin. Ce
# qui est élargi est le budget du *revise*, qui n'est le contrat de personne —
# et d'une seule tentative. Cette fonction ne REFUSE jamais rien : elle réessaie,
# puis laisse passer en journalisant. Un échec dur ici aurait déplacé l'ESCALATE
# d'une porte au lieu de le lever.
#
# Args: $1 = findings-file de première passe (source du terme 1)
#       $2 = chemin du plan révisé (sujet du terme 2)
# Returns: toujours 0 — l'appelant a déjà décidé que le plan a changé.
_fd_retry_if_section_still_missing() {
    local first_pass_findings="$1" plan_path="$2"

    # Budget : une seule relance par invocation de `_launch_revise_pilot`.
    [ "${_FD_REVISE_RETRIED:-0}" -eq 0 ] || return 0
    # Fail-safe : une information illisible SORT de la population.
    [ -r "$first_pass_findings" ] || return 0
    [ -r "$plan_path" ] || return 0

    # Terme 1 — l'architecte a réclamé la section.
    grep -qF -- 'Fire-Disposition' "$first_pass_findings" 2>/dev/null || return 0
    # Terme 2 — le plan révisé ne la porte toujours pas (même motif que le re-test
    # de journalisation plus bas : les deux lecteurs bougent ensemble, mika#2544).
    ! grep -qiE "$_FD_HEADING_RE" "$plan_path" 2>/dev/null || return 0

    # Armé avant toute action : un échec en aval ne doit pas rouvrir le budget.
    _FD_REVISE_RETRIED=1

    local fd_findings_file="${first_pass_findings%/*}/findings-1-fd.md"
    printf '%s\n' "FINDING SYNTHÉTIQUE — émis par dispatch-lib (mika#2306), pas par l'architecte.

F-FD [BLOQUANT] — la section \`## Fire-Disposition\` que la première passe
architecte a réclamée est TOUJOURS ABSENTE du plan révisé.

Le plan a bien été modifié, mais le finding n'a pas été traité. En l'état il part
au second passage architecte, où le Fire-Disposition Gate est SANS RECOURS
(« No ITERATE exists at second pass per the two-pass limit ») : le verdict sera
ESCALATE et le ticket ne sera jamais implémenté.

Action demandée, et elle seule : ajouter au plan une section \`## Fire-Disposition\`
nommant l'une des trois options canoniques de mika#1574, avec son détail
d'implémentation —
  (a) exception nommée en allowlist (défaut) : chaque violation existante reçoit
      une entrée grep-visible qui nomme la donnée précise, référence un ticket de
      suivi, et porte une assertion auto-nettoyante ;
  (b) livrer désarmé : \`#[ignore]\` / \`#[cfg(skip)]\` ou équivalent, plus un suivi
      tracké pour l'armer ;
  (c) halte-et-remontée : l'implémentation s'arrête et remonte à l'opérateur.

Si — et seulement si — le plan ne livre réellement AUCUN détecteur (test,
assertion, lint, garde CI, validateur, scan structurel, garde EndTurn), dis-le
explicitement dans la section plutôt que d'inventer une disposition : le gate est
alors N/A et cette phrase est ce qui le rend lisible.

Ne touche à rien d'autre du plan." > "$fd_findings_file" 2>/dev/null || {
        echo "WARN: fire_disposition_retry_findings_unwritable: cannot write $fd_findings_file — skipping retry" >&2
        return 0
    }

    echo "fire_disposition_revise_retried: ${REPO:-?}#${ISSUE_NUM:-?} — section absente du plan révisé alors que les findings de première passe la réclamaient ; relance unique du pilote de revise avec $(basename "$fd_findings_file")" >&2

    local fd_log_id="${LOG_ID:-unknown}-revise-fd-$(date +%s)"
    local fd_stdout; fd_stdout=$(mktemp /tmp/revise-fd-stdout-XXXXXX)
    local fd_stderr; fd_stderr=$(mktemp /tmp/revise-fd-stderr-XXXXXX)

    set +e
    # CWD_ARGS is intentionally word-split (multiple flags)
    # shellcheck disable=SC2086
    _pilot_log_dir; _pilot_max_turns "${LABELS:-}"; _run_pilot_sandboxed claude-pilot --verbose --log-dir "$_PILOT_LOG_DIR" --task-id "$fd_log_id" \
        ${_PILOT_MAX_TURNS:+--max-turns $_PILOT_MAX_TURNS} \
        --command "/mika-revise-plan" $CWD_ARGS \
        -- "@${fd_findings_file}" \
        >"$fd_stdout" 2>"$fd_stderr"
    set -e
    rm -f "$fd_stdout" "$fd_stderr"

    # La section est re-testée POUR JOURNALISER, jamais pour reboucler : le
    # compteur est déjà armé, donc aucun chemin ne réarme le lancement. C'est ce
    # qui réconcilie « une seule relance » et « l'événement doit savoir si la
    # section manque encore » — le prédicat est évalué deux fois, il n'autorise
    # l'action qu'une.
    #
    # Les deux événements sont de l'OBSERVABILITÉ PURE : consommés par
    # l'opérateur et par l'analyse de logs (mika#2205), relus par aucune branche
    # de ce fichier, sans effet sur le flot de la boucle. Régime attendu :
    # `fire_disposition_revise_retried` rare, `fire_disposition_still_missing_after_retry`
    # à zéro. Une occurrence soutenue du second dit que le pilote de revise ne
    # sait pas écrire la section — donc que le correctif est côté
    # `/mika-revise-plan` (suivi mika-platform), PAS un troisième essai ici.
    if ! grep -qiE "$_FD_HEADING_RE" "$plan_path" 2>/dev/null; then
        echo "fire_disposition_still_missing_after_retry: ${REPO:-?}#${ISSUE_NUM:-?} — la seconde tentative n'a pas produit la section ; le plan part au second passage architecte. Aucune troisième relance (budget épuisé)." >&2
    fi

    return 0
}

# mika#2636 — le rattrapage `## Taille estimée`, greffé sur la branche `sha256`
# RÉUSSIE de `_launch_revise_pilot`. COPIE STRUCTURELLE de
# `_fd_retry_if_section_still_missing` ci-dessus : même greffe, même budget,
# même forme de prédicat, même vocabulaire d'événement. Imiter terme pour terme
# plutôt qu'inventer une seconde mécanique pour la même classe est délibéré —
# le précédent a déjà payé ses leçons (mika#2544 sur la numérotation des titres,
# mika#2306 sur la source du prédicat).
#
# Le défaut qu'il ferme : le critère de convergence du revise est « le contenu a
# changé », jamais « le finding a été traité ». Un revise qui corrige une virgule
# sans ajouter la section réclamée est, pour la boucle, indistinguable d'un
# revise réussi ; elle enchaîne sur le second passage, qui ESCALATE, et l'unique
# itération a été dépensée pour rien.
#
# Le prédicat est une CONJONCTION DE DEUX `grep`, jamais un jugement :
#   1. l'architecte a réclamé la section ⇔ le findings-file de PREMIÈRE PASSE
#      contient la chaîne `Taille estimée` (le vocabulaire imposé par son propre
#      Plan-Size Gate) ;
#   2. la section est absente ⇔ le plan révisé ne porte pas le titre
#      (`$_PLAN_SIZE_HEADING_RE`, via le lecteur unique qui strippe les fences).
#
# La SOURCE du premier terme est portante, pas un détail de rédaction. C'est
# `$1` — le findings-file de première passe reçu par `_launch_revise_pilot`. Le
# findings ciblé que cette fonction écrit elle-même (`findings-1-size.md`) est
# INTERDIT comme source : il contient nécessairement la chaîne `Taille estimée`
# puisque c'est son objet, donc un prédicat qui le relirait serait vrai par
# construction — la garde relancerait même quand l'architecte n'a rien demandé,
# et le test de relance-unique resterait vert sur une garde qui ne regarde plus
# la sortie architecte. Le compteur casserait la boucle ; il ne rendrait pas le
# défaut visible. C'est le piège que mika#2306 a documenté ; on ne le retombe
# pas, et S8 le refuse par scan de source.
#
# Si l'un des deux termes est faux, RIEN ne se passe : comportement d'avant le
# correctif, bit pour bit. Un findings-file illisible SORT le dispatch de la
# population plutôt que de l'y faire entrer.
#
# Le BUDGET ARCHITECTE est inchangé : aucun appel `_arch_ask` sur ce chemin. Ce
# qui est élargi est le budget du *revise*, qui n'est le contrat de personne —
# et d'une seule tentative. CETTE FONCTION NE REFUSE JAMAIS RIEN : elle
# réessaie, puis laisse passer en journalisant. Un échec dur ici déplacerait
# l'ESCALATE d'une porte au lieu de le lever.
#
# Args: $1 = findings-file de première passe (source du terme 1)
#       $2 = chemin du plan révisé (sujet du terme 2)
# Returns: toujours 0 — l'appelant a déjà décidé que le plan a changé.
_plan_size_retry_if_section_still_missing() {
    local first_pass_findings="$1" plan_path="$2"

    # Budget : une seule relance par invocation de `_launch_revise_pilot`.
    [ "${_PLAN_SIZE_REVISE_RETRIED:-0}" -eq 0 ] || return 0
    # Fail-safe : une information illisible SORT de la population.
    [ -r "$first_pass_findings" ] || return 0
    [ -r "$plan_path" ] || return 0

    # Terme 1 — l'architecte a réclamé la section.
    grep -qF -- 'Taille estimée' "$first_pass_findings" 2>/dev/null || return 0
    # Terme 2 — le plan révisé ne la porte toujours pas. Même lecteur unique que
    # le re-test de journalisation plus bas, donc les deux strippent les blocs
    # clôturés : un plan qui DOCUMENTE le format sans le remplir ne passe pas.
    ! _plan_size_section_present "$plan_path" || return 0

    # Armé avant toute action : un échec en aval ne doit pas rouvrir le budget.
    _PLAN_SIZE_REVISE_RETRIED=1

    local size_findings_file="${first_pass_findings%/*}/findings-1-size.md"
    # Le seuil est capté dans une locale sur une ligne CO-LOCALISÉE avec son
    # résolveur : le corps du finding est une chaîne multi-ligne, et le scan de
    # co-location (S11) lit l'invocation logique, qu'une chaîne multi-ligne ne
    # joint pas. Lire `$_PLAN_SIZE_MAX_LOC` depuis l'intérieur du `printf`
    # accuserait donc le site — à juste titre : la valeur y serait celle d'un
    # appel antérieur.
    local _size_threshold; _plan_size_max_loc; _size_threshold="$_PLAN_SIZE_MAX_LOC"
    # mika#2693 — la règle est RENDUE ici avec le plafond de CE ticket, comme au
    # groom : les labels sont dans `LABELS`, que le lancement plus bas lit déjà.
    # Remettre le seul format à chevrons laissait le pilote de révision sans
    # plafond ni borne, donc libre de recopier l'exemple `200` de l'architecte.
    local _size_rule; _pilot_max_turns "${LABELS:-}"; _plan_size_rule "$_PILOT_MAX_TURNS"; _size_rule="$_PLAN_SIZE_RULE"
    printf '%s\n' "FINDING SYNTHÉTIQUE — émis par dispatch-lib (mika#2636), pas par l'architecte.

F-SIZE [BLOQUANT] — la section \`## Taille estimée\` que la première passe
architecte a réclamée est TOUJOURS ABSENTE du plan révisé.

Le plan a bien été modifié, mais le finding n'a pas été traité. En l'état il part
au second passage architecte, où le Plan-Size Gate est SANS RECOURS
(« No ITERATE exists at second pass per the two-pass limit ») : le verdict sera
ESCALATE et le ticket ne sera jamais implémenté.

Action demandée, et elle seule : ajouter au plan une section \`## Taille estimée\`
en suivant la règle ci-dessous : format, seuil par PR (${_size_threshold} lignes) et
borne par vol de CE ticket.

${_size_rule}

Ne touche à rien d'autre du plan." > "$size_findings_file" 2>/dev/null || {
        echo "WARN: plan_size_retry_findings_unwritable: cannot write $size_findings_file — skipping retry" >&2
        return 0
    }

    echo "plan_size_revise_retried: ${REPO:-?}#${ISSUE_NUM:-?} — section absente du plan révisé alors que les findings de première passe la réclamaient ; relance unique du pilote de revise avec $(basename "$size_findings_file")" >&2

    local size_log_id="${LOG_ID:-unknown}-revise-size-$(date +%s)"
    local size_stdout; size_stdout=$(mktemp /tmp/revise-size-stdout-XXXXXX)
    local size_stderr; size_stderr=$(mktemp /tmp/revise-size-stderr-XXXXXX)

    set +e
    # CWD_ARGS is intentionally word-split (multiple flags)
    # shellcheck disable=SC2086
    _pilot_log_dir; _pilot_max_turns "${LABELS:-}"; _run_pilot_sandboxed claude-pilot --verbose --log-dir "$_PILOT_LOG_DIR" --task-id "$size_log_id" \
        ${_PILOT_MAX_TURNS:+--max-turns $_PILOT_MAX_TURNS} \
        --command "/mika-revise-plan" $CWD_ARGS \
        -- "@${size_findings_file}" \
        >"$size_stdout" 2>"$size_stderr"
    set -e
    rm -f "$size_stdout" "$size_stderr"

    # La section est re-testée POUR JOURNALISER, jamais pour reboucler : le
    # compteur est déjà armé, donc aucun chemin ne réarme le lancement. C'est ce
    # qui réconcilie « une seule relance » et « l'événement doit savoir si la
    # section manque encore » — le prédicat est évalué deux fois, il n'autorise
    # l'action qu'une.
    #
    # Les deux événements sont de l'OBSERVABILITÉ PURE : consommés par
    # l'opérateur et par l'analyse de logs (mika#2205), relus par aucune branche
    # de ce fichier, sans effet sur le flot de la boucle. Régime attendu :
    # `plan_size_revise_retried` rare, `plan_size_still_missing_after_retry` à
    # zéro. Une occurrence soutenue du second dit que le pilote de revise NE SAIT
    # PAS écrire la section — donc que le correctif est côté
    # `/mika-revise-plan` (suivi mika-platform), PAS une troisième relance ici.
    if ! _plan_size_section_present "$plan_path"; then
        echo "plan_size_still_missing_after_retry: ${REPO:-?}#${ISSUE_NUM:-?} — la seconde tentative n'a pas produit la section ; le plan part au second passage architecte. Aucune troisième relance (budget épuisé)." >&2
    fi

    return 0
}

_cleanup_iterate_findings() {
    # Sweep $WORKTREE_DIR/.iterate/ on GROOMED success. PRESERVE on ESCALATE
    # for forensic access — the worktree TTL handles eventual cleanup, and the
    # findings file is the operator's primary forensic artifact when deciding
    # whether to retry, refactor, or kill the plan. Sweeping it on ESCALATE
    # deletes the evidence at exactly the moment it's most useful.
    [ -n "$WORKTREE_DIR" ] && [ -d "$WORKTREE_DIR" ] || return 0
    local findings_dir="$WORKTREE_DIR/.iterate"
    [ -d "$findings_dir" ] || return 0
    # mika#1943: le `[ -d ]` ci-dessus prouve que le chemin existe, jamais qu'il
    # est à nous. Sur refus on conserve — les findings sont de toute façon un
    # artefact forensique dont la préservation est le défaut sur ESCALATE.
    _assert_removable_worktree_path "$findings_dir" cleanup_iterate_findings || return 0
    rm -rf "$findings_dir" 2>/dev/null || true
    echo "_cleanup_iterate_findings: swept $findings_dir on GROOMED" >&2
}

# ===========================================================================
# mika#2641 — le motif d'un arrêt de groom est un FORMAT DE FIL
# ===========================================================================
#
# Ces valeurs atterrissent dans `tasks.result` **et**, via le lecteur moteur
# `try_report_groom_architect_unreadable` (`task_engine/dispatcher.rs`), dans
# `audit_events.after_value` — où l'opérateur en fait des `GROUP BY`. Deux
# orthographes couperaient une population en deux sans le dire, d'où une
# constante nommée de chaque côté et un scan de synchronisation shell ↔ Rust
# (`canonical_tokens::tests::mika2641_*`).
#
# La ligne porteuse est ANCRÉE EN DÉBUT DE LIGNE et lue ancrée — jamais un
# `contains` : le `result` d'un callback porte la prose du pilote, qui peut
# citer ce mécanisme même, et c'est le faux positif que mika#2050 a mesuré sur
# le Signal S et que mika#2545 a dû éviter sur le sien.
GROOM_HALT_CAUSE_LINE_PREFIX="Groom-halt-cause:"

# Le défaut : l'architecte a rendu un verdict, et c'est un refus. Comportement
# d'avant mika#2641, octet pour octet.
GROOM_HALT_CAUSE_VERDICT="verdict"

# L'architecte a répondu DEUX FOIS sans ligne de verdict lisible. Ce n'est pas
# une objection au plan — c'est une absence de signal, et AC2 exige qu'elle soit
# nommée comme telle plutôt que travestie en verdict.
#
# Le mot `unreadable` nu est DÉJÀ pris, à un autre sens :
# `executor.rs::GROOM_ESCALATE_VERDICT_UNREADABLE` désigne « la preuve en base
# n'a pas pu être lue » (colonne `result` NULL sur un callback terminal). Deux
# sens, deux couches ; le préfixe `architect_` est ce qui évite de couper deux
# populations sous un même mot.
GROOM_HALT_CAUSE_ARCHITECT_UNREADABLE="architect_unreadable"

# Le lecteur de disposition du MOTEUR a refusé de regarder la réponse : code
# `≥2` de `mika arch-disposition`, ou `mktemp`/écriture en échec dans
# l'enveloppe (mika#2996). Ce n'est ni un verdict, ni une absence de verdict de
# l'architecte : sa réponse n'a pas été lue.
#
# Le nom ne porte PAS `architect_`, et c'est la raison d'être de la constante :
# `try_report_groom_architect_unreadable` (`task_engine/dispatcher.rs`) compte la
# population « l'architecte n'a pas rendu de verdict », et un refus local qui y
# entrerait est la classe mika#1772 exactement.
#
# Elle n'a PAS de lecteur Rust dans cette tranche : le refus reste lisible dans
# `tasks.result` par la ligne `Groom-halt-cause:` et par l'annexe
# `REFUSED (arch-disposition, mika#2194) <motif>` que `_deliver_callback` y
# appose. Un lecteur viendra si la cause apparaît en production.
GROOM_HALT_CAUSE_DISPOSITION_READER_REFUSED="disposition_reader_refused"

# mika#3118 — LE PLAN LUI-MÊME déclare une halte, et la convergence du groom la
# porte jusqu'au moteur au lieu d'écrire un feu vert par-dessus.
#
# Le 19/11, le groom `93828860` est sorti en `status: success` sur un plan dont
# la ligne 11 était `## HALTE — la borne du groom est dépassée`, suivie de
# « La décision appartient à Vincent … Le groom n'en choisit aucune. » Le callout
# `second-pass (GROOMED)` a été écrit, l'auto-fire a lancé le pilote `137111d7` :
# 1,34 $ et zéro commit. Le 17/11, la même classe a coûté un pilote tué à la main
# (`be5cca2e`, plan portant `## HALTE BORNE — le périmètre ne tient pas`).
#
# DEUX VALEURS ET JAMAIS UNE (mika#2205). « Le plan déclare une halte » et « je
# n'ai pas pu lire si le plan déclare une halte » sont deux populations, et une
# population fusionnée n'est plus soustractible — c'est la discipline que le vol 1
# a appliquée à `ready_absent_at_autofire` contre `consent_unreadable_at_autofire`.
#
# DEUX CONSTANTES RUST LEUR RÉPONDENT DEPUIS mika#3181, et l'égalité est exigée
# À L'OCTET. `task_engine/dispatcher.rs` porte les jumelles
# `GROOM_HALT_CAUSE_PLAN_HALT_DECLARED` et
# `GROOM_HALT_CAUSE_PLAN_HALT_UNREADABLE`, et son lecteur
# `try_report_groom_plan_halt` les compare par ÉGALITÉ — jamais par préfixe
# `plan_halt_` — pour écrire une ligne `audit_events` sous le `tool_name`
# `groom_plan_halt_declared`, la cause en `after_value` (mika#3176). Le parseur
# `groom_halt_cause`, lui, lit toujours une cause QUELCONQUE : son test
# `some_future_cause` le pin.
#
# DONC CHANGER UNE VALEUR ICI SANS TOUCHER AU RUST FAIT ROUGIR LA CI : deux des
# assertions de
# `mika2641_the_halt_cause_wire_format_is_synchronised_shell_to_rust`
# (`canonical_tokens.rs`) cherchent les DEUX lignes d'affectation ci-dessous
# OCTET POUR OCTET — affectation en colonne 0, guillemets compris — et c'est
# leur message qui dit quoi réaligner. Les deux causes voyagent dans la même
# colonne `tasks.result` que le `Outcome: PLAN_GROOMED` d'un groom sain : le
# recensement a son dénominateur sans ligne de sonde neuve (mika#3050).

# Le plan porte un titre de halte. C'est une décision que le groom n'a pas prise
# et qu'il ne peut pas prendre : la convergence route vers `_escalate_groom`.
GROOM_HALT_CAUSE_PLAN_HALT_DECLARED="plan_halt_declared"

# Le plan a été trouvé mais n'a pas pu être LU. Fail-closed, et la direction est
# l'INVERSE de celle de `_pilot_declared_halt` (mika#3142) — là-bas un faux
# positif RETIENT un artefact (la perte que mika#1282 existe pour empêcher), ici
# un faux négatif LANCE un vol sur un plan en halte. Un vol ne part jamais *parce
# que* la lecture a échoué (mika#2981).
GROOM_HALT_CAUSE_PLAN_HALT_UNREADABLE="plan_halt_unreadable"

_escalate_groom() {
    # Phase D escalation helper (mika#1271) — fail loudly per mika#1033 precedent
    # when the architect returns ESCALATE (first-pass or second-pass). Writes the
    # architect's escalation rationale to $WORKTREE_DIR/.iterate/escalate-<stage>.md
    # for operator forensic access, and stamps its own terminal disposition on
    # RESULT so the callback delivers an actionable halt rather than a generic
    # "no PR" message.
    #
    # Findings are PRESERVED on ESCALATE — never swept. Worktree TTL handles
    # eventual cleanup. The findings file is the operator's primary forensic
    # artifact when deciding whether to retry, refactor, or kill the plan.
    #
    # mika#2545 — THE PRODUCER STAMPS ITS OWN FACT, and the class of the marker
    # is the whole change.
    #
    # This function used to write `PIPELINE FAILURE:`. That marker is what puts a
    # turn into `self-dev-callback`'s RETRYABLE population (§ *On pipeline
    # failure*), so an ESCALATE — a TERMINAL grooming verdict by the exit
    # contract of `/mika-groom-ticket` — was auto-replayed. Measured on the groom
    # of mika#2542, 2026-09-26: eight dispatches between 13:06:14Z and 13:20:54Z,
    # each ESCALATE on the same cause, each consuming the `groom` slot. The
    # `pipeline_retry_count >= 2` budget the prompt poses could never bound it —
    # no engine code reads it, the write it prescribes lands on a task whose
    # `trigger_type = 'callback'` (which `update_task_status` refuses), and each
    # replay is born with fresh metadata. Class mika#2158: *a counter zeroed by
    # the action it counts bounds nothing.*
    #
    # So the marker becomes `GROOM ESCALATED (terminal):` — same substance,
    # another class — and the disposition line becomes `Outcome: ESCALATE`, which
    # `_measure_cycle_output`'s P4 predicate has enumerated all along while
    # NOTHING ever wrote it (class mika#2205: a predicate on an empty population
    # reads exactly like a healthy one). The house had already decided this was
    # the name of the fact; all that was left was to write it.
    #
    # `_set_outcome_line` (mika#2492) rather than a concatenation: it strips any
    # prior line-anchored `Outcome:` and appends, which makes "exactly one
    # `Outcome:` line" true BY CONSTRUCTION rather than by ordering luck — the
    # plan-validation block may already have posed one by the time we get here.
    # Called LAST so the engine-reason block below stays inside the body.
    #
    # mika#2641 — LA CAUSE DÉCIDE DU CORPS, et c'est tout le contenu d'AC2.
    #
    # Jusqu'ici cette fonction écrivait inconditionnellement
    # `Verdict: ESCALATE — human review required`, y compris quand l'architecte
    # n'avait rendu AUCUN verdict — une affirmation fausse, et littéralement ce
    # qu'AC2 nomme (« un motif distinct, ET NON UN VERDICT »).
    #
    # Le défaut `verdict` garantit AC3 : un ESCALATE explicite reste terminal et
    # son `RESULT` est identique à l'octet près.
    #
    # Args:
    #   $1: stage label — "first-pass" | "second-pass-after-ready" | "second-pass-after-iterate"
    #   $2: architect content (the escalation rationale text)
    #   $3: architect session_id (for callback observability + log correlation)
    #   $4: cause — "$GROOM_HALT_CAUSE_VERDICT" (défaut) |
    #       "$GROOM_HALT_CAUSE_ARCHITECT_UNREADABLE" |
    #       "$GROOM_HALT_CAUSE_DISPOSITION_READER_REFUSED" (mika#2996, passée par
    #       `_halt_groom_on_reader_refusal`) |
    #       "$GROOM_HALT_CAUSE_PLAN_HALT_DECLARED" |
    #       "$GROOM_HALT_CAUSE_PLAN_HALT_UNREADABLE" (mika#3118, passées par
    #       `_groom_plan_halt_gate`, un site par cause — une variable
    #       `$_gate_cause` partagée économiserait un appel mais ferait perdre au
    #       scan S-c son prédicat le plus fort, « chaque site nomme sa cause PAR
    #       LA CONSTANTE »). Les HUIT sites d'appel la
    #       passent explicitement ; le défaut existe pour qu'un appelant inconnu
    #       reproduise le comportement d'hier, et le scan de cardinalité
    #       (`test-dispatch-lib.sh`, S-c) refuse qu'un site l'omette — un appel
    #       sans cause produirait un `RESULT` plausible, donc aucun test
    #       comportemental ne verrait la classe.
    local stage="$1" content="$2" session_id="$3"
    local cause="${4:-$GROOM_HALT_CAUSE_VERDICT}"

    local findings_dir="$WORKTREE_DIR/.iterate"
    mkdir -p "$findings_dir" 2>/dev/null || true
    local findings_file="$findings_dir/escalate-${stage}.md"
    printf '%s\n' "$content" > "$findings_file" 2>/dev/null || true

    case "$cause" in
        "$GROOM_HALT_CAUSE_VERDICT")
            echo "iterate_groom_loop: ESCALATE at ${stage} — terminal, no auto-replay (mika#2545; findings at ${findings_file})" >&2
            RESULT="${RESULT}
GROOM ESCALATED (terminal): mika-arch escalated at ${stage}.
Verdict: ESCALATE — human review required.
Session: ${session_id}
Architect findings preserved at: ${findings_file}"
            ;;
        "$GROOM_HALT_CAUSE_ARCHITECT_UNREADABLE")
            echo "iterate_groom_loop: ${GROOM_HALT_CAUSE_ARCHITECT_UNREADABLE} at ${stage} — the architect emitted no parsable verdict line, twice (mika#2641; findings at ${findings_file})" >&2
            # AUCUNE ligne `Verdict:` — il n'y a pas de verdict à rapporter.
            #
            # La ligne de motif porte DEUX champs positionnels — la cause puis
            # l'étape — avant sa prose. C'est ce qui évite au lecteur moteur un
            # SECOND littéral à garder en phase : sans l'étape ici, il faudrait
            # la relire sur la ligne `GROOM ESCALATED (terminal):` ci-dessus, et
            # ce serait deux formats de fil au lieu d'un.
            RESULT="${RESULT}
GROOM ESCALATED (terminal): mika-arch answered at ${stage} without a parsable verdict line.
${GROOM_HALT_CAUSE_LINE_PREFIX} ${GROOM_HALT_CAUSE_ARCHITECT_UNREADABLE} ${stage} — no READY/ITERATE/GROOMED/ESCALATE line in two attempts (initial + corrective retry). This is an absence of signal, NOT an objection to the plan.
Session: ${session_id}
Architect findings preserved at: ${findings_file}"
            ;;
        "$GROOM_HALT_CAUSE_DISPOSITION_READER_REFUSED")
            echo "iterate_groom_loop: ${GROOM_HALT_CAUSE_DISPOSITION_READER_REFUSED} at ${stage} — the engine's disposition reader refused the response; no architect retry (mika#2996; findings at ${findings_file})" >&2
            # AUCUNE ligne `Verdict:` : il n'y a pas de verdict, et la réponse de
            # l'architecte n'a même pas été lue.
            #
            # La prose nomme le MOTEUR. Elle ne dit pas « the architect never
            # emitted », parce que c'est faux ici — et c'est la seule phrase que
            # l'opérateur verra dans `tasks.result` (PR#2028).
            #
            # Deux champs positionnels — la cause puis l'étape — comme le bras
            # ci-dessus : un seul format de fil (D4).
            #
            # La prose RENVOIE à l'annexe sans en RECOPIER le marqueur, et c'est
            # une condition de justesse, pas un choix de style :
            # `_annex_arch_disposition_refusal` est idempotente par un `grep -qF`
            # du marqueur dans `RESULT`, donc une citation littérale ici ferait
            # croire à l'annexe qu'elle a déjà posé le motif, et l'opérateur
            # lirait un renvoi vers un paragraphe absent. Mesuré par la sonde de
            # cette tranche, sur les trois sites.
            RESULT="${RESULT}
GROOM ESCALATED (terminal): the engine's disposition reader refused the architect's response at ${stage}.
${GROOM_HALT_CAUSE_LINE_PREFIX} ${GROOM_HALT_CAUSE_DISPOSITION_READER_REFUSED} ${stage} — \`mika arch-disposition\` could not read the response (exit ≥2, or a local mktemp/write failure). The architect was NOT asked again: this is a local refusal, not a missing verdict line. The engine's own motive is annexed to this result below, under the arch-disposition refusal marker of mika#2194.
Session: ${session_id}
Architect findings preserved at: ${findings_file}"
            ;;
        "$GROOM_HALT_CAUSE_PLAN_HALT_DECLARED")
            echo "iterate_groom_loop: ${GROOM_HALT_CAUSE_PLAN_HALT_DECLARED} at ${stage} — the plan declares a halt in a heading; the convergence is NOT a green light (mika#3118; findings at ${findings_file})" >&2
            # AUCUNE ligne `Verdict:` — l'architecte a bien rendu `GROOMED`, et
            # c'est précisément ce que ce bras refuse de propager : écrire
            # `Verdict: ESCALATE` attribuerait à l'architecte un refus qu'il n'a
            # pas prononcé (classe mika#1772). Le refus vient du PLAN.
            #
            # Deux champs positionnels — la cause puis l'étape — comme les deux
            # bras ci-dessus : un seul format de fil.
            RESULT="${RESULT}
GROOM ESCALATED (terminal): the plan converged on GROOMED but declares a halt of its own at ${stage}.
${GROOM_HALT_CAUSE_LINE_PREFIX} ${GROOM_HALT_CAUSE_PLAN_HALT_DECLARED} ${stage} — the plan carries a halt heading, so it reserves a decision for the operator that grooming cannot take. mika-arch answered GROOMED; the plan's own halt overrides it. No GROOMED callout was written, so no dispatch gate reads this ticket as groomed. The plan is committed and pushed: read it, take the decision, then re-apply the \`ready\` label.
Session: ${session_id}
Architect findings preserved at: ${findings_file}"
            ;;
        "$GROOM_HALT_CAUSE_PLAN_HALT_UNREADABLE")
            echo "iterate_groom_loop: ${GROOM_HALT_CAUSE_PLAN_HALT_UNREADABLE} at ${stage} — the plan was found but could not be read; refusing the green light (mika#3118; findings at ${findings_file})" >&2
            # La population SŒUR de celle du dessus, et jamais la même ligne :
            # « le plan déclare une halte » et « je n'ai pas pu lire si le plan
            # déclare une halte » sont deux faits, et un `GROUP BY` qui les
            # fusionnerait ne pourrait plus soustraire l'un de l'autre
            # (mika#2205).
            RESULT="${RESULT}
GROOM ESCALATED (terminal): the plan for this ticket was found but could not be read at ${stage}.
${GROOM_HALT_CAUSE_LINE_PREFIX} ${GROOM_HALT_CAUSE_PLAN_HALT_UNREADABLE} ${stage} — whether the plan declares a halt is UNKNOWN, and a flight never departs because a read failed (mika#2981). This is NOT a halt the plan declared: do not read it as one. mika-arch answered GROOMED. Check the plan file's permissions and presence in the worktree, then re-apply the \`ready\` label.
Session: ${session_id}
Architect findings preserved at: ${findings_file}"
            ;;
        *)
            # Bras BRUYANT, jamais muet (motif `dispatch_substrate_diagnostic`).
            # Le shell n'a pas d'exhaustivité de compilateur, donc ce bras est ce
            # qui en tient lieu : il NOMME la valeur non reconnue.
            #
            # Il n'affirme NI un verdict NI un motif. Les deux erreurs ne coûtent
            # pas la même chose : écrire `Verdict: ESCALATE` pour une cause
            # inconnue rejoue le défaut de mika#2641, et écrire
            # `Groom-halt-cause: architect_unreadable` poserait une valeur
            # d'audit FAUSSE dans la population que ce ticket crée. Ne rien
            # affirmer sur la cause est la seule lecture honnête.
            echo "WARN: iterate_groom_loop: _escalate_groom at ${stage} received an unrecognized cause '${cause}' — escalating without asserting a cause (mika#2641)" >&2
            RESULT="${RESULT}
GROOM ESCALATED (terminal): mika-arch halted at ${stage} for an unrecognized cause '${cause}'.
Session: ${session_id}
Architect findings preserved at: ${findings_file}"
            ;;
    esac

    # mika#2338 — when the ESCALATE was written by the ENGINE (review-anchor
    # attestation withheld after the corrective re-prompt), say so: the cause
    # line travels into RESULT, and the failure reason names the engine rather
    # than the architect. Recognized by the full line shape at line start
    # (_engine_escalation_line), never by `[mika-engine]` alone — an architect
    # ESCALATE whose prose echoes the re-prompt keeps its own reason.
    local engine_line
    engine_line=$(printf '%s\n' "$content" | _engine_escalation_line)
    if [ -n "$engine_line" ]; then
        echo "iterate_groom_loop: engine escalation at ${stage} — review-anchor attestation withheld (mika#2338)" >&2
        RESULT="${RESULT}
Engine reason: ${engine_line}"
        GROOM_LOOP_FAILURE_REASON="engine ESCALATE (${stage}): review-anchor attestation withheld"
    fi

    _set_outcome_line "Outcome: ESCALATE — ${stage}"
}

_halt_groom_on_reader_refusal() {
    # Arrête le groom sur un refus du lecteur de disposition (mika#2996), SANS
    # relance : la relance de mika#1823 / mika#2641 est un remède de format
    # adressé à l'architecte, et ici sa réponse n'a pas été lue.
    #
    # UNE fonction pour TROIS sites, et ce n'est pas qu'une économie de lignes :
    # trois escalades recopiées divergeraient (mika#2158), et le scan de
    # cardinalité de `declare -f _iterate_groom_loop` compte les appels à
    # `_escalate_groom` VISIBLES dans ce corps — un corps séparé ne s'y voit pas,
    # donc l'attente de 5 du scan de mika#2641 reste vraie telle quelle.
    #
    # Appelée aux TROIS sites de lecture, entre la capture et `_trail_append` :
    # avant, pour qu'aucune ligne `UNPARSED` ne soit écrite au trail pour un
    # refus (AC-R4).
    #
    # Args: $1 = stage ("first-pass" | "second-pass-after-ready" |
    #       "second-pass-after-iterate"), $2 = libellé de trail
    #       ("groom-ticket" | "second-review"), $3 = réponse de l'architecte,
    #       $4 = session_id.
    #
    # Rend TOUJOURS 0, comme les deux enveloppes et pour la même raison : les
    # sites l'appellent en position d'instruction sous `set -e` vivant. C'est le
    # `return 1` du SITE qui sort de la boucle — voir le commentaire du site.
    local stage="$1" trail_skill="$2" content="$3" session_id="$4"
    # Jeton distinct, et NU : ni `(fuzzy)` — le canal fuzzy vaut `0` sur un
    # refus —, ni `-after-retry`, puisqu'il n'y a jamais de relance après lui.
    # Il ne matche donc pas le filtre de la sonde AC4, qui lit
    # `READY-after-retry` et `GROOMED-after-retry`.
    _trail_append "$trail_skill" "$session_id" "REFUSED-reader"
    _escalate_groom "$stage" "$content" "$session_id" "$GROOM_HALT_CAUSE_DISPOSITION_READER_REFUSED"
    return 0
}

# ---------------------------------------------------------------------------
# mika#3118 — LA GRAMMAIRE DE HALTE, MESURÉE ET NON PRESCRITE.
#
# Les deux incidents écrivent la halte de la même façon : un TITRE H2 dont le
# premier mot est `HALTE`.
#
#   ## HALTE — la borne du groom est dépassée              (l. 11, plan du 19/11)
#   ## HALTE BORNE — le périmètre ne tient pas, …          (l.  9, plan du 17/11)
#
# Mesure sur les 1331 fichiers de `docs/plans/` : `^## *HALTE` apparie EXACTEMENT
# UN fichier — le vrai positif. Le second vit sur `59c94bb1` et n'a jamais été
# mergé. L'ancre H2 est ce qui exclut les trois classes de faux positifs
# réalistes, toutes mesurées :
#
#   forme                              où                          pourquoi non
#   `**HALTE 1 —**` … `**HALTE 4 —**`  plans 2420/2518, l. 572-700  gras, pas un titre
#   `HALTE borne : N lignes`           45+ citations de mika#2693    jamais en `^## `
#   `HALTE borne[[:space:]]*:`         dispatch-lib.sh et ses suites hors docs/plans/
#
# PAS DE FENÊTRE DE TÊTE, et c'est une décision plutôt qu'un oubli. Un titre H2
# `HALTE` au milieu d'un plan est un VRAI positif : la mesure sur 1331 fichiers
# n'a pas eu besoin d'une fenêtre pour n'apparier qu'un fichier, et ajouter une
# borne ne pourrait que fabriquer des faux négatifs dans la direction coûteuse.
# C'est l'inverse de `_pilot_declared_halt`, dont la fenêtre de 120 lignes est
# obligatoire parce que la règle y est CITÉE près de la tête de chaque log.
#
# LA GRAMMAIRE N'EST PAS PRESCRITE DANS LES PROMPTS, et c'est un choix argumenté.
# (i) Prescrire une forme ne protège pas de la dérive d'un LLM — le détecteur
# doit mordre sur l'observé, pas sur le prescrit, et mika#3142 a tranché la même
# question dans le même sens. (ii) Le prompt de groom porte depuis mika#3122 une
# contrainte lexicale PORTANTE : `_OPERATOR_RESERVED_RULE` ne doit épeler ni
# `## Fire-Disposition` ni `## Taille estimée`, sans quoi les deux rattrapages
# `_fd_retry_if_section_still_missing` et `_plan_size_retry_if_section_still_missing`
# relanceraient un pilote de revise à chaque ITERATE sur un finding synthétique
# faux. Y ajouter une grammaire de halte, c'est un littéral de plus à tenir en
# phase dans la zone la plus fragile du fichier, pour un gain nul sur le
# détecteur. Le risque résiduel — une halte écrite en H3, en anglais — est nommé
# au § Risques du plan, non résolu, et le filet de jugement de mika#3122 reste en
# première ligne.
#
# TROIS CODES ET NON DEUX, parce que la direction du fail-safe l'exige. Ici un
# faux négatif LANCE un vol sur un plan en halte (1,34 $ / zéro commit le 19/11 ;
# un pilote tué à la main le 17/11) quand un faux positif ne coûte qu'un dispatch
# retenu, le plan poussé et un repose de label. L'indétermination penche donc
# vers la halte — mais `plan_halt_declared` et `plan_halt_unreadable` sont deux
# populations (mika#2205), donc l'indétermination a son propre code plutôt que
# d'emprunter celui de la halte.
#
# UNE HERE-STRING ET JAMAIS UN TUBE — correctif mesuré de mika#2055, pas une
# préférence. `grep -q` sort au premier match et ferme son entrée ; un producteur
# encore en écriture prend SIGPIPE et sort en 141, que le `pipefail` de cette
# bibliothèque promeut en statut du pipeline — le prédicat répondrait « pas de
# halte » pour un plan qui en porte une. `scripts/verify-no-sigpipe-grep.sh` ne
# le verrait pas : son vocabulaire de producteurs est `printf|echo` seulement.
# Et sur un fichier de plan le dépassement du tampon de 64 KiB dépend de la
# taille, donc le faux négatif serait INTERMITTENT.
# ---------------------------------------------------------------------------

# Le motif, délibérément COURT : deux dièses en début de ligne, espaces libres,
# puis le mot. `HALTE BORNE` passe par `HALTE` ; une forme qu'il n'apparie pas
# répond « pas de halte », et c'est le risque nommé plus haut.
_PLAN_HALT_DECL_RE='^##[[:space:]]*HALTE'

# _plan_declared_halt <chemin> — le plan déclare-t-il une halte ?
#
# Prédicat pur : UN argument, aucune variable globale lue, aucun effet de bord.
# Structurellement calqué sur `_pilot_declared_halt` (8293), à la direction du
# fail-safe près.
#
# Rend :
#   0 — le plan porte un titre de halte
#   1 — le plan a été LU et ne porte aucun motif. L'absence de motif dans un
#       fichier lu n'est pas une indétermination : c'est une réponse négative.
#   2 — INDÉTERMINÉ : chemin vide, fichier absent, non lisible, lecture en échec,
#       ou contenu vide. Un contenu vide est bien une indétermination et non une
#       réponse négative : `_find_issue_plan` filtre à >500 octets, donc un plan
#       qu'il a rendu et qui se lit vide est une anomalie de LECTURE.
#       L'appelant en fait `plan_halt_unreadable`, jamais `plan_halt_declared`.
_plan_declared_halt() {
    local _path="${1:-}" _body
    [ -n "$_path" ]                                 || return 2
    [ -f "$_path" ]                                 || return 2
    [ -r "$_path" ]                                 || return 2
    _body=$(cat -- "$_path" 2>/dev/null)            || return 2
    [ -n "$_body" ]                                 || return 2
    grep -qE -- "$_PLAN_HALT_DECL_RE" <<<"$_body"   || return 1
    return 0
}

_groom_plan_halt_gate() {
    # mika#3118 — UN PLAN QUI DÉCLARE UNE HALTE NE SORT PAS DU GROOM EN FEU VERT.
    #
    # Posée aux DEUX bras qui convergent sur `GROOMED`, et AVANT
    # `_write_canonical_callout`. L'ordre est la moitié du correctif : une fois le
    # callout écrit, `check_grooming_markers` (Pin B) laisse passer un `ready`
    # réappliqué par la porte webhook, donc une porte posée après le callout
    # laisserait la porte de derrière ouverte. C'est pourquoi la variante « après
    # le retour de `_iterate_groom_loop` » a été pesée et refusée.
    #
    # LE PLAN RE-RÉSOLU, et non celui que le site tient dans `$plan_path`. Ce
    # n'est pas une économie : `_write_canonical_callout` re-résout lui aussi, et
    # la porte doit lire le fichier que le callout va DÉCLARER groomé, pas celui
    # que l'architecte a lu 2000 lignes plus tôt. Au bras `iterate-to-groomed` un
    # pilote de revise a tourné entre les deux et a pu renommer le plan : lire
    # `$plan_path` y fabriquerait un `plan_halt_unreadable` sur un groom sain.
    #
    # PLAN INTROUVABLE ⇒ 0, et c'est la seule exception à la direction du
    # fail-safe. Le reste du ticket penche vers la halte parce qu'un faux négatif
    # lance un vol sur un plan arrêté (1,34 $ pour zéro commit le 19/11) ; ici
    # escalader prendrait au `GROOM_PROOF_UNBOUND_GRACE` sa population. Cette
    # grâce est comptée par `groom_proof_unbound_to_plan` (seul écrivain :
    # `skills/executor.rs:2346`) et son chemin est le refus que
    # `_write_canonical_callout` rend tout seul deux lignes plus loin. La porte le
    # laisse donc intact : elle ne refuse que ce qu'elle a LU.
    #
    # Args: $1 = stage ("second-pass-after-ready" | "second-pass-after-iterate"),
    #       $2 = constats de l'architecte, $3 = session_id.
    #
    # Rend 0 — rien à refuser : la convergence continue et le site écrit son
    #          callout.
    # Rend 1 — la convergence est DÉTOURNÉE : `_escalate_groom` a déjà stampé
    #          `RESULT` avec sa cause, et le site doit sortir en 1 sans appeler
    #          `_write_canonical_callout` ni `_cleanup_iterate_findings` — les
    #          constats sont préservés sur une escalade, comme à tous les autres
    #          sites.
    local stage="$1" content="$2" session_id="$3"

    local _gate_plan=""
    _gate_plan=$(_find_issue_plan) || _gate_plan=""
    if [ -z "$_gate_plan" ]; then
        echo "groom_plan_halt_gate: no issue-scoped plan for $REPO#$ISSUE_NUM at ${stage} — the halt gate reads nothing and refuses nothing; _write_canonical_callout renders its own refusal (mika#3118)" >&2
        return 0
    fi

    # `if … then … else` plutôt qu'un appel nu suivi de `$?` : le handler
    # `dev-groom` arme `set -e`, et un prédicat qui rend 1 en position
    # d'instruction avorterait cette fonction avant le `case`. Ça ne mord pas
    # aujourd'hui — `_iterate_groom_loop` est appelée comme condition de `if`,
    # donc errexit est suspendu sur toute son étendue dynamique — mais c'est
    # l'idiome que le site de `_retry2_status` emploie déjà, et pour la même
    # raison : la sûreté doit survivre au premier refactor de l'appelant.
    local _gate_rc
    if _plan_declared_halt "$_gate_plan"; then
        _gate_rc=0
    else
        _gate_rc=$?
    fi

    case "$_gate_rc" in
        0)
            echo "groom_plan_halt_gate: ${_gate_plan##*/} declares a halt in a heading at ${stage} — routing $REPO#$ISSUE_NUM to ESCALATE instead of GROOMED (mika#3118)" >&2
            GROOM_LOOP_FAILURE_REASON="the plan declares a halt of its own (a heading whose first word is HALTE), so the GROOMED convergence is not a green light — the decision it reserves for the operator is one grooming cannot take"
            _escalate_groom "$stage" "$content" "$session_id" "$GROOM_HALT_CAUSE_PLAN_HALT_DECLARED"
            return 1
            ;;
        2)
            echo "groom_plan_halt_gate: ${_gate_plan} was found but could not be read at ${stage} — refusing the green light for $REPO#$ISSUE_NUM (mika#3118)" >&2
            GROOM_LOOP_FAILURE_REASON="the plan was found but could not be read, so whether it declares a halt is UNKNOWN; a flight never departs on an unread plan (mika#2981), and this is NOT a halt the plan declared"
            _escalate_groom "$stage" "$content" "$session_id" "$GROOM_HALT_CAUSE_PLAN_HALT_UNREADABLE"
            return 1
            ;;
    esac

    # Lu, aucun titre de halte. La réponse négative est la seule qui laisse la
    # convergence passer, et elle la laisse passer à l'octet près.
    return 0
}

_write_canonical_callout() {
    # Phase D canonical body-callout writer (mika#1271). Called from
    # _iterate_groom_loop on GROOMED success. Prepends the canonical 3-line
    # callout block to the issue body so downstream dispatch gates (Pin B /
    # check_grooming_markers in executor.rs) pass with a verified architect
    # verdict.
    #
    # Sole structural writer as of sub-PR 7b: the Class D recovery shim
    # (_verify_and_write_body_callout, mika#1123) and its post-flight call site
    # in _run_claude_pilot were retired now that the iterate loop's architect
    # convergence provides the verified verdict directly.
    #
    # Idempotent: if all three dispatch-gate signals are already in the body
    # (branch line + plan path + second-pass GROOMED marker), skip writing.
    # The organic LLM writer in the dev-groom skill prompt may still emit a
    # callout until the dev-groom-prompt-update follow-up ships; the
    # idempotency check absorbs that overlap cleanly.
    #
    # Args:
    #   $1: stage label — "ready-to-groomed" | "iterate-to-groomed"
    #   $2: architect session_id (for forensic correlation in the body)
    local stage="$1" session_id="$2"

    [ -n "$WORKTREE_DIR" ] && [ -d "$WORKTREE_DIR" ] || {
        echo "WARN: write_canonical_callout: WORKTREE_DIR unset or missing" >&2; return 1; }
    [ -n "$REPO" ] && [ -n "$ISSUE_NUM" ] && [ -n "$BRANCH" ] || {
        echo "WARN: write_canonical_callout: REPO/ISSUE_NUM/BRANCH unset" >&2; return 1; }

    # Compose the Grooming history line per stage. Every form must carry a
    # verdict marker that `executor.rs::check_grooming_markers` recognises,
    # otherwise the ticket stays structurally invisible to the dispatch gate and
    # gets re-groomed forever (mika#2012).
    #
    # `ready-single-pass` exists because the first-pass READY disposition is a
    # LEGITIMATE grooming exit (/mika-groom-ticket Phase 3 step 10: "Disposition:
    # READY — plan is sound. Commit the staged plan […] and skip to Phase 5").
    # Before mika#2012 it had no stage at all, so this function returned 1, no
    # verdict was written, and the gate never saw the ticket as groomed.
    #
    # Its line must NOT claim "second-pass (GROOMED)" — no second pass ran, and a
    # body that says otherwise is a lie the next reader inherits. It carries its
    # own truthful marker instead, mirroring the shape of the existing
    # "second-pass (READY, paraphrased GROOMED" variant.
    local history_line
    case "$stage" in
        ready-to-groomed)
            history_line="> - **Grooming history:** first-pass (READY) → second-pass (GROOMED) — session-id: ${session_id}"
            ;;
        iterate-to-groomed)
            history_line="> - **Grooming history:** first-pass (ITERATE) → revised → second-pass (GROOMED) — session-id: ${session_id}"
            ;;
        ready-single-pass)
            history_line="> - **Grooming history:** first-pass (READY, single-pass GROOMED) — no second pass required — session-id: ${session_id}"
            ;;
        *)
            # Operator-visible, not just a stderr WARN: an unknown stage means a
            # grooming run produced no verdict marker, which is exactly the
            # silent failure mode mika#2012 was filed for. Make it greppable.
            echo "write_canonical_callout_unknown_stage: stage=\"$stage\" repo=${REPO} issue=${ISSUE_NUM} — NO VERDICT WRITTEN, ticket will re-groom (mika#2012)" >&2
            return 1
            ;;
    esac

    # Locate the plan file via _find_issue_plan (mika#1421 — filename pattern
    # with content-fallback for date-prefix slug-tail filenames).
    local plan_path
    plan_path=$(_find_issue_plan) || {
        echo "WARN: write_canonical_callout: no issue-scoped plan file for $REPO#$ISSUE_NUM" >&2
        return 1
    }
    # The body must carry a REPO-RELATIVE path: it is read by humans on GitHub
    # and by the dispatch gate against the branch, neither of which can resolve
    # a machine-local absolute path. If the strip below is a no-op the plan is
    # not under the worktree, and writing it verbatim would put an absolute path
    # into a public issue body (mika#2012 U3).
    local plan_relpath="${plan_path#"$WORKTREE_DIR/"}"
    case "$plan_relpath" in
        /*)
            echo "write_canonical_callout_plan_outside_worktree: repo=${REPO} issue=${ISSUE_NUM} plan=${plan_path} worktree=${WORKTREE_DIR} — refusing to write an absolute path into the issue body" >&2
            return 1
            ;;
    esac
    [ -f "$WORKTREE_DIR/$plan_relpath" ] || {
        echo "write_canonical_callout_plan_missing: repo=${REPO} issue=${ISSUE_NUM} plan=${plan_relpath} — file not present in worktree" >&2
        return 1
    }

    # mika#2981 — publier le plan VALIDÉ pour que la preuve de groom le porte.
    #
    # La porte de provenance (mika#2287) acceptait n'importe quelle preuve de
    # groom du ticket : sur un ticket à plusieurs vols, celle du vol 1 laissait
    # partir dev-pilot pour le vol N. La preuve doit donc nommer SON plan, et
    # `plan_relpath` est le seul chemin fiable à cet instant — il vient d'être
    # strippé, borné au worktree et vérifié présent, et contrairement à
    # `$VALID_PLAN` il n'est pas vide sur un re-dispatch.
    #
    # L'affectation est AVANT le court-circuit d'idempotence ci-dessous : un
    # corps déjà estampillé est un succès du producteur, et sa preuve doit
    # porter le plan tout autant.
    GROOM_CALLOUT_PLAN="$plan_relpath"

    # Fetch current body for idempotency check.
    local current_body
    current_body=$(gh issue view "$ISSUE_NUM" --repo "senara-solutions/$REPO" \
        --json body -q '.body' 2>/dev/null) || {
        echo "WARN: write_canonical_callout: gh issue view failed for $REPO#$ISSUE_NUM" >&2
        return 1
    }

    # Same three-signal check the dispatch gate uses in
    # executor.rs::check_grooming_markers (Pin B).
    local has_branch has_plan has_verdict
    has_branch=$(printf '%s' "$current_body" | grep -cF '> - **Branch:**' || true)
    has_plan=$(printf '%s' "$current_body" | grep -cF 'docs/plans/' || true)
    # This pattern MUST stay in lockstep with executor.rs's three verdict regexes
    # (GROOMED_VERDICT_RE, PARAPHRASED_GROOMED_RE, SINGLE_PASS_GROOMED_RE).
    # Drift between them is not cosmetic: a form the gate accepts but this check
    # misses makes the writer believe the body is unstamped, so it prepends a
    # SECOND callout block on every pass. That is the callout stacking measured
    # on mika#1962 (2 blocks) — the previous `\(GROOMED\)` required an immediate
    # closing paren and therefore missed the canonical
    # `second-pass (GROOMED — session-id: …)` shape the writer itself emits.
    # Character class mirrors Rust's `[\s\)\.,;:—-]` exactly — no member added,
    # none dropped. (`—` is multi-byte: under a UTF-8 locale it is one class
    # member; under LC_ALL=C its three bytes become three members, which only
    # widens acceptance and so cannot produce a false negative.)
    has_verdict=$(printf '%s' "$current_body" | grep -cE 'second-pass \(GROOMED[[:space:]).,;:—-]|second-pass \(READY, paraphrased GROOMED|first-pass \(READY, single-pass GROOMED' || true)

    # mika#3174 — QUATRIÈME prédicat : le callout présent nomme-t-il CE plan ?
    #
    # Les trois signaux ci-dessus répondent correctement à « la porte de dispatch
    # passerait-elle sur ce corps ? » — c'est leur raison d'être, et leur lockstep
    # avec `executor.rs::check_grooming_markers` est ce qui les garde justes. Ils
    # répondent MAL à « ai-je déjà écrit CE callout ? ». Les deux questions
    # coïncident tant qu'un ticket n'a qu'un vol ; elles divergent dès le second.
    #
    # Mesuré sur le vol 2 de mika#3118 : le corps portait encore le callout
    # COMPLET du vol 1 — même branche, plan `2026-11-22-002`, marqueur
    # `second-pass (GROOMED)`. Les trois signaux étaient là, aucun ne nomme un
    # plan en particulier (`has_plan` compte la sous-chaîne `docs/plans/`, pas le
    # plan courant), et le producteur s'est tu en annonçant un succès idempotent.
    # Aucun callout n'a été écrit pour le plan que ce groom venait de valider.
    #
    # ON DÉLÈGUE LA LECTURE, on n'ajoute pas un grep. Grepper ici le jeton du
    # callout contre `plan_relpath` créerait un SECOND site de correspondance
    # d'un jeton dont mika#2608 a fermé l'inventaire à un, et ré-introduirait en
    # bash la seconde implémentation que mika#2194 a retirée.
    # `_extract_plan_path` passe le corps par fichier (jamais argv) et rend la
    # forme normalisée, relative à la racine du dépôt — la même que
    # `plan_relpath`, donc la comparaison est une égalité de chaînes et aucune
    # renormalisation locale n'est ajoutée (en ajouter une serait une seconde
    # politique de chemins).
    #
    # DIRECTION DU FAIL-SAFE : sur `rc = 1` (aucun callout lisible) comme sur
    # `rc ≥ 2` (« je n'ai pas pu regarder »), ON ÉCRIT. Les deux erreurs ne
    # coûtent pas le même prix : écrire est idempotent — le chemin REPLACE
    # ci-dessous strippe le préambule et repose un bloc unique, donc une écriture
    # de trop coûte une édition d'issue et produit un corps correct. Un
    # court-circuit de trop est exactement le défaut mesuré : un corps qui garde
    # le callout d'un autre vol, et un dispatch que la porte de provenance laisse
    # partir sur la mauvaise preuve.
    #
    # `_extract_plan_path` écrit déjà son propre diagnostic bruyant sur `rc ≥ 2` :
    # on ne le double pas, on ne l'avale pas.
    local body_plan body_plan_rc=0
    body_plan=$(_extract_plan_path "$current_body") || body_plan_rc=$?

    if [ "$has_branch" -gt 0 ] && [ "$has_plan" -gt 0 ] && [ "$has_verdict" -gt 0 ] \
       && [ "$body_plan_rc" -eq 0 ] && [ "$body_plan" = "$plan_relpath" ]; then
        echo "write_canonical_callout: dispatch-gate signals already present in $REPO#$ISSUE_NUM body — skipping (idempotent)" >&2
        return 0
    fi

    # Purement diagnostique : ne décide rien, ne rend rien, dit seulement pourquoi
    # on ne s'est pas arrêté. Placé APRÈS la conjonction, donc il ne tire que sur
    # un corps complet qui nomme un autre plan (ou illisible) — jamais sur un
    # corps partiel, pour lequel le commentaire REPLACE ci-dessous dit déjà le
    # motif. Sans les deux plans dans la ligne, l'opérateur voit une écriture sans
    # savoir ce qu'elle remplace.
    if [ "$has_branch" -gt 0 ] && [ "$has_plan" -gt 0 ] && [ "$has_verdict" -gt 0 ]; then
        echo "write_canonical_callout_stale_plan: repo=${REPO} issue=${ISSUE_NUM} body_plan=${body_plan:-<unreadable>} rc=${body_plan_rc} current_plan=${plan_relpath} — complete callout names another plan, replacing (mika#3174)" >&2
    fi

    local head_sha
    head_sha=$(git -C "$WORKTREE_DIR" rev-parse --short HEAD 2>/dev/null)

    local callout_block
    callout_block=$(cat <<CALLOUT_EOF
> - **Branch:** \`${BRANCH}\`
> - **Plan:** \`${plan_relpath}\` (committed on branch @ \`${head_sha}\`)
${history_line}
CALLOUT_EOF
    )

    # REPLACE, never stack (mika#2012 U3). We only reach here when at least one
    # of the three signals was missing, which means the body may still carry a
    # PARTIAL callout — a Branch line with no verdict, a stale Plan path from a
    # prior branch, a recovery callout from mika#1123. Prepending on top of that
    # leaves two callout blocks in the body: the reader cannot tell which is
    # authoritative, and the older block's stale plan path outlives the branch it
    # named. Measured on mika#1962: 2 stacked blocks, the older one carrying no
    # verdict at all.
    #
    # Strip existing callout lines from the PREAMBLE ONLY, then prepend the
    # single authoritative block.
    #
    # Preamble-scoped, not whole-body: a callout line is structurally always at
    # the top of the body, but the same text can legitimately appear lower down
    # inside a fenced block — a ticket that documents the callout format quotes
    # these exact lines. mika#2012's own issue body does. A body-wide `grep -v`
    # would silently delete that documentation while "fixing" a formatting bug.
    # We stop stripping at the first line that is neither a callout nor blank,
    # which also absorbs the blank lines between stacked blocks.
    local stripped_body
    stripped_body=$(printf '%s' "$current_body" | awk '
        BEGIN { preamble = 1 }
        preamble && /^> - \*\*(Branch|Plan|Grooming history):\*\*/ { next }
        preamble && /^[[:space:]]*$/ { next }
        { preamble = 0 }
        { print }
    ')

    local new_body
    new_body=$(printf '%s\n\n%s' "$callout_block" "$stripped_body")
    local tmpfile
    tmpfile=$(mktemp /tmp/canonical-callout-XXXXXX.md)
    printf '%s' "$new_body" > "$tmpfile"

    # mika#1309: capture stderr from gh issue edit so failure cause is visible.
    # The previous `2>/dev/null` silently dropped permission/rate-limit/network
    # errors, leaving the dispatch-gate signals missing without operator-visible
    # cause. We also redirect stdout to /dev/null (gh prints URL on success)
    # and route stderr to a captured variable so it can be surfaced in the WARN
    # line on failure.
    local gh_stderr gh_exit
    gh_stderr=$(gh issue edit "$ISSUE_NUM" --repo "senara-solutions/$REPO" \
        --body-file "$tmpfile" 2>&1 >/dev/null)
    gh_exit=$?
    if [ "$gh_exit" -eq 0 ]; then
        echo "write_canonical_callout: wrote canonical callout to $REPO#$ISSUE_NUM (stage=$stage, session=$session_id)" >&2
        rm -f "$tmpfile"
        return 0
    else
        echo "WARN: write_canonical_callout: gh issue edit failed for $REPO#$ISSUE_NUM (exit=$gh_exit): ${gh_stderr:-<empty>}" >&2
        rm -f "$tmpfile"
        return 1
    fi
}

# Records why _iterate_groom_loop is about to fail, and mirrors it to stderr.
#
# mika#1772: the loop has 18 `return 1` sites — guard trips, a missing plan, a
# failed architect call, a response with no content, three architect refusals,
# an unconverged revise pilot, an unparsable disposition — and every one of
# them used to collapse into the same hardcoded sentence at the call site:
# "architect convergence did not complete … Plan exists on branch but architect
# verdict is missing." On the 2026-08-28 dispatches of mika#2013 the loop never
# reached the architect and no plan existed, so that sentence sent the operator
# hunting a verdict for a file that was never written.
#
# Recording and warning in one act is what keeps the invariant true: a future
# `return 1` copied from a neighbouring site brings its reason with it. The
# variable is global by design (KTD1) — `_iterate_groom_loop` is called
# directly, not in a subshell or pipeline, so the value reaches the caller.
# Same shape as PUSH_VIOLATION_EVIDENCE.
_groom_warn() {
    GROOM_LOOP_FAILURE_REASON="$1"
    echo "WARN: iterate_groom_loop: $1" >&2
}

# mika#2296 — an architect pass that returned an EMPTY `.content`.
#
# This used to be reported as a missing JSON field, which sent the reader
# looking for a transport defect. The measured cause is a budget defect: a
# reasoning model counts its thinking in the OUTPUT budget, so on a heavy brief
# the thinking exhausts `llm_max_tokens` before the verdict line is ever
# emitted. The provider answers 200 with a well-formed envelope whose `content`
# is empty — nothing is missing, the answer is genuinely empty. That ambiguity
# cost three attempts and four tickets.
#
# The engine-side confirmation is one grep, named here so the reader does not
# have to know it exists. Message only — the caller's guard and its `return 1`
# are unchanged.
_groom_warn_empty_content() {
    _groom_warn "$1 returned an EMPTY .content (not a malformed response): the architect \
answered with no visible text. Most likely the model spent its whole output budget on \
internal reasoning before emitting the verdict (mika#2296) — confirm with \
\`grep llm_reasoning_budget_exhausted \$MIKA_SPIRIT_LOG_FILE\`, whose line carries \
output_tokens/max_tokens, and raise \`llm_max_tokens\` in that agent's config.toml if it fired."
}

# mika#2996 — toute relance UNPARSED porte le plan en revue.
#
# Les deux relances de `_iterate_groom_loop` (mika#1823, mika#2641) acceptent la
# disposition rendue à leur tour. Tant qu'elles envoyaient un prompt correctif
# de ~380 caractères, la garde d'ancrage de mika#2037 — qui ne s'arme qu'au-dessus
# de `review_anchor_min_brief_chars` — ne tournait pas sur ce tour, et un READY
# ou un `Verdict: GROOMED` non ancré faisait avancer la chaîne. Mesuré le
# 2026-10-31, trace `15ea28bd` : la revue d'un AUTRE plan, acceptée en
# `READY-after-retry`.
#
# Le plan est donc recopié à l'octet entre deux lignes-marqueurs. Le moteur
# (`review_anchor::anchor_reference`) vérifie les ancres contre ce qui est entre
# les deux, jamais contre le texte correctif. Les deux lignes sont écrites ici
# EN LITTÉRAL et doivent rester égales à `RETRY_PLAN_BEGIN` / `RETRY_PLAN_END` :
# `review_anchor_unparsed_retry_2996.rs` exécute ces fonctions et y cherche les
# constantes Rust. Les changer d'un côté seulement fait rougir ce test.
#
# Le faux positif que le seuil de 2 000 évitait — exiger une preuve qu'un brief
# sans le plan ne peut pas contenir — disparaît : le brief contient le plan.
#
# $1 : le plan. Illisible → retour 1, donc pas de relance du tout : une relance
# sans plan rouvrirait le trou au lieu d'échouer.
_append_retry_plan_envelope() {
    local plan="$1"
    [ -n "$plan" ] && [ -r "$plan" ] || return 1
    printf '\nThe plan under review is repeated below, verbatim, between the two marker lines. Any READY or GROOMED disposition still owes the review-anchor attestation, and its anchor lines are checked against this plan only, not against the instructions above (mika#2996).\n\n'
    printf '%s\n' '----- BEGIN PLAN UNDER REVIEW (mika#2996) -----'
    cat -- "$plan" || return 1
    # Un plan sans fin de ligne finale collerait le marqueur à sa dernière ligne.
    [ -z "$(tail -c 1 -- "$plan")" ] || printf '\n'
    printf '%s\n' '----- END PLAN UNDER REVIEW (mika#2996) -----'
}

# mika#1823 — le prompt correctif de PREMIÈRE passe, à définition unique.
#
# $1 : le plan en revue, recopié dans la relance (mika#2996).
# Stdout : le chemin du fichier temporaire. L'APPELANT le supprime.
# Retour : 0, ou 1 si `mktemp` échoue ou si le plan est illisible.
_first_pass_retry_prompt() {
    local f
    f=$(mktemp -t mika-arch-retry-XXXXXX.md 2>/dev/null) || return 1
    {
        printf 'Your previous plan-review response is missing the required `Disposition:` line.\n\n'
        printf 'Please re-emit your findings and end with exactly ONE of these three lines as the last non-empty line of your response:\n\n'
        printf '    Disposition: READY\n'
        printf '    Disposition: ITERATE\n'
        printf '    Disposition: ESCALATE\n\n'
        printf 'The routing engine parses this line as the verdict — its absence blocks the pipeline (see mika#1823).\n'
        _append_retry_plan_envelope "$1"
    } > "$f" || { rm -f "$f"; return 1; }
    printf '%s' "$f"
}

# mika#2641 — le prompt correctif de SECONDE passe, à définition unique.
#
# R-b : deux copies divergeraient, et c'est la leçon que `grooming_marker.rs` a
# dû engraver une fois (mika#2158) — un prédicat recopié prend du retard sans
# que rien ne rougisse. Les deux sites de seconde passe appellent ceci.
#
# PORTE LE PLAN, ET C'EST ASSERTÉ (V4 de mika#2641, réécrit par mika#2996).
# Jusqu'à mika#2996 ce prompt était court PAR CONTRAT : on craignait qu'au-dessus
# de `review_anchor_min_brief_chars` la garde d'ancrage s'arme sur un brief qui
# ne contient pas le plan, et que l'architecte ne puisse produire aucune ancre.
# La crainte était juste, mais le remède laissait l'autre sens ouvert : sous le
# seuil, un `Verdict: GROOMED` rendu à la relance était accepté sans aucune
# preuve, et GROOMED ramène le dispatch vers dev-pilot (mika#996). Le prompt
# porte désormais le plan (`_append_retry_plan_envelope`), donc la garde s'arme
# ET l'architecte a sous les yeux ce qu'il doit citer.
#
# $1 : le plan en revue, recopié dans la relance (mika#2996).
# Stdout : le chemin du fichier temporaire. L'APPELANT le supprime.
# Retour : 0, ou 1 si `mktemp` échoue ou si le plan est illisible.
_second_pass_retry_prompt() {
    local f
    f=$(mktemp -t mika-arch-second-retry-XXXXXX.md 2>/dev/null) || return 1
    {
        printf 'Your previous second-pass review response is missing the required `Verdict:` line.\n\n'
        printf 'Please re-emit your findings and end with exactly ONE of these two lines as the last non-empty line of your response:\n\n'
        printf '    Verdict: GROOMED\n'
        printf '    Verdict: ESCALATE\n\n'
        printf 'The routing engine parses this line as the verdict — its absence halts the groom (see mika#2641).\n'
        _append_retry_plan_envelope "$1"
    } > "$f" || { rm -f "$f"; return 1; }
    printf '%s' "$f"
}

# mika#2641 — une ligne de disposition ITERATE explicite en seconde passe.
#
# `_parse_verdict` n'a délibérément aucun bras ITERATE (pas de troisième passe),
# donc une seconde passe qui écrit `Disposition: ITERATE` rend une chaîne vide,
# exactement comme une réponse tronquée. Ce n'est pourtant PAS un illisible :
# AC1 exclut nommément ITERATE (« ni READY, ni ITERATE, ni ESCALATE
# explicite »). C'est une objection lisible, et elle garde le terminal d'avant
# mika#2641 — cause `verdict`, sans relance — plutôt que d'être relancée puis
# étiquetée « absence de signal ». Lu ancré en début de ligne (emphase markdown
# tolérée) : un préambule qui CITE la disposition de première passe en prose ne
# doit pas priver la réponse de sa relance.
#
# Stdin : la réponse de l'architecte. Retour : 0 si une telle ligne existe.
_second_pass_explicit_iterate() {
    grep -qE '^[[:space:]>*_`-]*(Verdict|Disposition)[*_`]*:[[:space:]*_`]*ITERATE([^[:alnum:]_]|$)'
}

_iterate_groom_loop() {
    # Phase D — the iterate-loop state machine (mika#1271).
    #
    # Architect-driven groom convergence with five terminal states:
    #   READY    → second-pass GROOMED → _write_canonical_callout "ready-to-groomed"
    #   READY    → second-pass *      → _escalate_groom "second-pass-after-ready"
    #   ITERATE  → revise → second-pass GROOMED → _write_canonical_callout "iterate-to-groomed"
    #   ITERATE  → revise → second-pass *      → _escalate_groom "second-pass-after-iterate"
    #   ESCALATE (first-pass)                   → _escalate_groom "first-pass"
    #
    # GROOMED paths preserve findings in $WORKTREE_DIR/.iterate/ until cleanup
    # at the end of the success branch. ESCALATE paths PRESERVE findings for
    # operator forensic access (worktree TTL handles eventual sweep).
    #
    # Always-on for the dev-groom skill. As of sub-PR 7b the Class D recovery
    # shim is retired; non-zero return from this loop means the dispatch gate
    # may not be satisfied by a canonical writer block on this run, but the
    # pilot's organic write in the dev-groom skill prompt remains a fallback
    # until the dev-groom-prompt-update follow-up ships.
    #
    # Guards: requires WORKTREE_DIR, ISSUE_NUM, REPO; finds the plan file via
    # `_find_issue_plan` (issue-scoped filename pattern first, content-grep
    # fallback for date-prefix slug-tail filenames per mika#1421).
    # Returns 1 if any guard fails.

    # Cleared on entry, deliberately WITHOUT `local`: the caller reads it after
    # a non-zero return, and a local would restore the old unnamed failure.
    GROOM_LOOP_FAILURE_REASON=""

    [ -n "$WORKTREE_DIR" ] && [ -d "$WORKTREE_DIR" ] || {
        _groom_warn "WORKTREE_DIR unset or missing"; return 1; }
    [ -n "$ISSUE_NUM" ] && [ -n "$REPO" ] || {
        _groom_warn "ISSUE_NUM or REPO unset"; return 1; }

    # Locate the plan file via _find_issue_plan (mika#1421 — filename pattern
    # with content-fallback for date-prefix slug-tail filenames).
    local plan_path
    plan_path=$(_find_issue_plan) || {
        _groom_warn "no issue-scoped plan file for $REPO#$ISSUE_NUM"
        return 1
    }

    echo "iterate_groom_loop: invoking mika-arch first-pass on $(basename "$plan_path")" >&2

    # Phase 1 — first-pass with UNPARSED retry (mika#1823).
    #
    # Kimi k2.5 occasionally omits the required "Disposition:" line even after
    # the engine's required_suffix_line guard has done its single re-prompt.
    # Without a retry here, the first UNPARSED forces PIPELINE FAILURE and the
    # ticket is stranded until manual re-kick. The pre-existing solution doc
    # `docs/solutions/2026-05-21-groom-post-flight-recovery-without-architect-verdict.md`
    # (see § 80) already identified this remedy as a followup — never landed
    # until this PR.
    #
    # Retry envelope: 1 initial + 1 retry. The retry reuses $session_id so the
    # architect sees its own prior turn and can complete it (idempotent). If
    # the second attempt is also UNPARSED the loop falls out of the `for` with
    # an empty $disposition and terminates in the `*)` arm of the case below
    # (bounded, no infinite loop) — it does NOT return 1 from inside this loop.
    local resp1 content1 session_id disposition attempt
    for attempt in 1 2; do
        if [ "$attempt" -eq 1 ]; then
            resp1=$(_arch_ask_with_retry "mika-arch-groom-ticket" "$plan_path") || {
                _groom_warn "first-pass _arch_ask failed$(_arch_ask_error_suffix)"
                return 1
            }
        else
            # Retry: corrective payload as an @-file so _arch_ask injects it
            # verbatim. Session preserved so the architect sees its own prior
            # response and can complete it in-place.
            # mika#2996 — la relance porte le plan, pour que la garde d'ancrage
            # s'arme sur ce tour comme sur celui qu'il répare.
            local retry_prompt; retry_prompt=$(_first_pass_retry_prompt "$plan_path") || {
                _groom_warn "cannot build retry prompt (mktemp failed, or the plan became unreadable — mika#2996)"
                return 1
            }
            # Forme sûre sous `set -e` (mika#2641) : une affectation dont la
            # substitution échoue avorte AVANT la ligne suivante, donc le
            # `rm -f` et le WARN ne tourneraient pas. Les trois sites de relance
            # de cette boucle portent la même forme — en corriger deux sur trois
            # aurait laissé la trappe sous deux orthographes.
            local _retry_status
            if resp1=$(_arch_ask_with_retry "mika-arch-groom-ticket" "$retry_prompt" "$session_id"); then
                _retry_status=0
            else
                _retry_status=$?
            fi
            rm -f "$retry_prompt"
            [ "$_retry_status" -eq 0 ] || {
                _groom_warn "retry _arch_ask failed$(_arch_ask_error_suffix)"
                return 1
            }
        fi
        content1=$(printf '%s' "$resp1" | jq -r '.content // empty' 2>/dev/null)
        session_id=$(printf '%s' "$resp1" | jq -r '.metadata.session_id // empty' 2>/dev/null)
        # mika#2296 — the two failures are told apart. An empty `.content` and a
        # missing `.metadata.session_id` used to share one message naming a JSON
        # field, so a budget defect read as a transport defect.
        [ -n "$content1" ] || {
            _groom_warn_empty_content "first-pass"
            return 1
        }
        [ -n "$session_id" ] || {
            _groom_warn "first-pass response missing .metadata.session_id (the envelope itself \
is incomplete — this is NOT the mika#2296 empty-content case)"
            return 1
        }
        disposition=$(printf '%s' "$content1" | _parse_disposition)
        # mika#2996 — un refus du lecteur n'est pas un UNPARSED. Lu ICI, entre la
        # capture et le trail : plus bas, la ligne `UNPARSED` serait déjà écrite.
        #
        # Le `_groom_warn` est au SITE et non dans le garde, et c'est une
        # contrainte structurelle : `_reason_pairing_check` exige que chaque
        # `return 1` de ce corps ait son écrivain de motif dans sa fenêtre de
        # trois lignes. Le `return 1` est au site pour la même raison qu'ailleurs
        # dans cette boucle — c'est lui qui sort, le garde rend toujours 0.
        if _arch_disposition_refused; then
            _groom_warn "the engine's disposition reader refused the first-pass response (mika#2996) — \
no architect retry; the architect was not asked again"
            _halt_groom_on_reader_refusal "first-pass" "groom-ticket" "$content1" "$session_id"
            return 1
        fi
        local _trail_suffix=""
        _disposition_was_fuzzy && _trail_suffix=" (fuzzy)"
        local _attempt_marker=""
        [ "$attempt" -gt 1 ] && _attempt_marker="-after-retry"
        _trail_append "groom-ticket" "$session_id" "${disposition:-UNPARSED}${_trail_suffix}${_attempt_marker}"
        case "$disposition" in
            READY|ITERATE|ESCALATE)
                [ "$attempt" -gt 1 ] && echo "INFO: iterate_groom_loop: disposition recovered on retry ($disposition) — mika#1823" >&2
                break
                ;;
        esac
        if [ "$attempt" -eq 1 ]; then
            _groom_warn "first-pass disposition UNPARSED; retrying _arch_ask once with corrective prompt (mika#1823)"
        fi
    done

    case "$disposition" in
        READY)
            echo "iterate_groom_loop: first-pass READY; invoking mika-arch second-pass" >&2
            # Phase 2 — second-pass with UNPARSED retry (mika#2641).
            #
            # Le patron est celui de la PREMIÈRE passe (mika#1823, livré le
            # 2026-07-25) porté ici : 1 essai initial + 1 relance, prompt
            # correctif court en fichier, session portée (D6 — l'architecte doit
            # voir son propre préambule pour le compléter), et le `-after-retry`
            # au trail.
            #
            # Ce que ça ferme : avant mika#2641 le `*)` du `case` attrapait une
            # chaîne vide AU MÊME TITRE qu'un `Verdict: ESCALATE`, donc une
            # réponse tronquée côté modèle devenait un `Outcome: ESCALATE`
            # terminal — groom perdu, et gel de tout re-dispatch par mika#2545.
            # Mesuré le 2026-10-02 sur le groom de mika#2617, dont le fichier de
            # constats préservé ne contenait qu'un préambule de deux phrases.
            local resp2 content2 verdict attempt2 forensic2="" explicit_iterate2=0
            for attempt2 in 1 2; do
                local _pass_label2="second-pass"
                if [ "$attempt2" -eq 1 ]; then
                    resp2=$(_arch_ask_with_retry "mika-arch-second-review" "$plan_path" "$session_id") || {
                        _groom_warn "second-pass _arch_ask failed$(_arch_ask_error_suffix)"; return 1; }
                else
                    _pass_label2="second-pass retry"
                    local retry2; retry2=$(_second_pass_retry_prompt "$plan_path") || {
                        _groom_warn "cannot build second-pass retry prompt (mktemp failed, or the plan became unreadable — mika#2996)"
                        return 1
                    }
                    # `if … then … else` plutôt que `local st=$?` : sous `set -e`
                    # — et le handler `dev-groom` l'arme — une affectation dont
                    # la substitution échoue AVORTE avant la ligne suivante, donc
                    # le `rm -f` ci-dessous ne tournerait pas et le WARN non plus.
                    # Ça ne mord pas aujourd'hui parce que `_iterate_groom_loop`
                    # est appelée comme condition de `if` (errexit suspendu sur
                    # toute son étendue dynamique), mais cette sûreté vit 2000
                    # lignes plus loin et le premier refactor du site d'appel la
                    # retire. C'est l'idiome que `_arch_ask_with_retry` emploie
                    # déjà, une fonction plus haut.
                    local _retry2_status
                    if resp2=$(_arch_ask_with_retry "mika-arch-second-review" "$retry2" "$session_id"); then
                        _retry2_status=0
                    else
                        _retry2_status=$?
                    fi
                    rm -f "$retry2"
                    [ "$_retry2_status" -eq 0 ] || {
                        _groom_warn "second-pass retry _arch_ask failed$(_arch_ask_error_suffix)"
                        return 1
                    }
                fi
                content2=$(printf '%s' "$resp2" | jq -r '.content // empty' 2>/dev/null)
                # D5 — un `.content` vide n'est JAMAIS un unreadable : mika#2296
                # a établi que c'est un défaut de BUDGET avec son propre remède,
                # et le fondre ici effacerait un diagnostic qui a coûté trois
                # tentatives et quatre tickets à établir.
                [ -n "$content2" ] || {
                    _groom_warn_empty_content "$_pass_label2"; return 1; }
                # Les DEUX tentatives sont préservées pour les constats.
                #
                # Sans ça, la relance écraserait la réponse de la 1ʳᵉ tentative,
                # qui est la plus riche : le mode d'échec mesuré est une
                # troncature APRÈS des constats réels et avant la ligne de
                # verdict. L'opérateur n'aurait plus que la réponse à un prompt
                # correctif de 347 octets — une régression d'observabilité sur le
                # fichier qui EST son artefact forensique principal (c'est celui
                # que l'incident fondateur du 2026-10-02 a laissé derrière lui).
                if [ -n "$forensic2" ]; then
                    forensic2="${forensic2}

--- retry attempt ${attempt2} ---

${content2}"
                else
                    forensic2="$content2"
                fi
                verdict=$(printf '%s' "$content2" | _parse_verdict)
                # mika#2996 — même garde qu'en première passe, et le `$forensic2`
                # plutôt que `$content2` : le fichier de constats garde les deux
                # tentatives quand il y en a eu deux.
                if _arch_disposition_refused; then
                    _groom_warn "the engine's disposition reader refused the second-pass response after a READY first pass (mika#2996) — \
no architect retry; the architect was not asked again"
                    _halt_groom_on_reader_refusal "second-pass-after-ready" "second-review" "$forensic2" "$session_id"
                    return 1
                fi
                local _trail_suffix_v=""
                _disposition_was_fuzzy && _trail_suffix_v=" (fuzzy)"
                local _attempt_marker_v=""
                [ "$attempt2" -gt 1 ] && _attempt_marker_v="-after-retry"
                _trail_append "second-review" "$session_id" "${verdict:-UNPARSED}${_trail_suffix_v}${_attempt_marker_v}"
                case "$verdict" in
                    GROOMED|ESCALATE)
                        [ "$attempt2" -gt 1 ] && echo "INFO: iterate_groom_loop: second-pass verdict recovered on retry ($verdict) — mika#2641" >&2
                        break
                        ;;
                esac
                # Une ITERATE explicite est une objection lisible, pas un
                # illisible : aucune relance (AC1 l'exclut nommément).
                if printf '%s' "$content2" | _second_pass_explicit_iterate; then
                    explicit_iterate2=1
                    break
                fi
                if [ "$attempt2" -eq 1 ]; then
                    _groom_warn "second-pass verdict UNPARSED (after a READY first pass); retrying _arch_ask once with a corrective prompt (mika#2641)"
                fi
            done

            # Une ITERATE explicite prend le terminal d'un refus — cause
            # `verdict`, `RESULT` d'avant mika#2641 à l'octet près.
            local route2="$verdict"
            [ "$explicit_iterate2" -eq 1 ] && route2="ESCALATE"
            case "$route2" in
                GROOMED)
                    echo "iterate_groom_loop: converged on GROOMED for $REPO#$ISSUE_NUM (session $session_id)" >&2
                    # mika#3118 — AVANT le callout, et c'est tout le correctif :
                    # une fois le body stampé, `check_grooming_markers` (Pin B)
                    # laisse un `ready` réappliqué dispatcher le pilote par la
                    # porte webhook. La porte rend 1 quand elle a détourné la
                    # convergence ; `_escalate_groom` a alors déjà stampé
                    # `RESULT`, et les constats restent préservés.
                    _groom_plan_halt_gate "second-pass-after-ready" "$forensic2" "$session_id" || return 1
                    _write_canonical_callout "ready-to-groomed" "$session_id" || \
                        echo "WARN: canonical_callout_failed — dispatch gate will reject next ready unless pilot organic write or operator-direct rescue fills the body callout" >&2
                    _cleanup_iterate_findings
                    GROOM_LOOP_FAILURE_REASON=""
                    return 0
                    ;;
                ESCALATE)
                    # AC3 — un refus EXPLICITE reste terminal, et son `RESULT`
                    # est identique à l'octet près au comportement d'avant.
                    # `$forensic2` vaut `$content2` sans relance ; après une
                    # relance il garde la 1ʳᵉ tentative dans le fichier de
                    # constats, et `RESULT` ne porte que son chemin.
                    GROOM_LOOP_FAILURE_REASON="architect refused on second pass after a READY first pass"
                    _escalate_groom "second-pass-after-ready" "$forensic2" "$session_id" "$GROOM_HALT_CAUSE_VERDICT"
                    return 1
                    ;;
                *)
                    # AC2 — deux illisibles d'affilée. Terminal, mais à MOTIF
                    # distinct : `_parse_verdict` rend GROOMED, ESCALATE ou rien,
                    # donc ce bras ne fire que sur vide. R-f — ce motif voyage
                    # dans `tasks.result` et c'est TOUT ce que l'opérateur voit
                    # (PR#2028) ; dire « l'architecte a refusé » l'envoie lire une
                    # objection qui n'existe pas, classe mika#1772 exactement.
                    GROOM_LOOP_FAILURE_REASON="second pass (after READY) produced no parsable verdict line after ${attempt2} attempts (initial + mika#2641 corrective retry) — the architect never emitted a 'Verdict:' line; this is an absence of signal, not an objection to the plan"
                    _escalate_groom "second-pass-after-ready" "$forensic2" "$session_id" "$GROOM_HALT_CAUSE_ARCHITECT_UNREADABLE"
                    return 1
                    ;;
            esac
            ;;
        ITERATE)
            echo "iterate_groom_loop: first-pass ITERATE — launching revise pilot with findings" >&2
            # Write architect findings to a tempfile in $WORKTREE_DIR/.iterate/
            # (out-of-namespace from .claude/ to avoid collision with the
            # slash-command snapshot that _set_up_worktree copies in).
            local findings_dir="$WORKTREE_DIR/.iterate"
            mkdir -p "$findings_dir" 2>/dev/null || {
                _groom_warn "cannot create $findings_dir"; return 1; }
            local findings_file="$findings_dir/findings-1.md"
            # mika#3122 — la règle de décision réservée est APPENDUE ICI, après
            # le contenu architecte, parce que CE FICHIER EST LE PROMPT du pilote
            # de révision : `_launch_revise_pilot` le lance avec `-- "@…"` et
            # rien d'autre (:10521). Poser la garde ailleurs la poserait sur le
            # canal du donneur d'ordre et non sur celui de l'exécutant — ce que
            # mesure `docs/solutions/prompt-engineering/2026-09-07-une-garde-de-`
            # `prompt-doit-vivre-sur-le-canal-que-lexecutant-lit.md`. Le canal
            # sert déjà à prescrire au réviseur : les deux rattrapages y écrivent
            # des findings synthétiques (:10709, :10844).
            #
            # CE QUE LA RÈGLE N'ÉCRIT PAS est la condition de ce site : ce
            # fichier est grep par les termes 1 de
            # `_fd_retry_if_section_still_missing` (:10675) et de
            # `_plan_size_retry_if_section_still_missing` (:10806), chacun sur le
            # TITRE de la section qu'il réclame. `_OPERATOR_RESERVED_RULE`
            # n'orthographie ni l'un ni l'autre — ses voisines y sont citées par
            # numéro — faute de quoi les deux rattrapages tireraient à chaque
            # ITERATE avec un finding synthétique faux. Tenu par OR5.
            printf '%s\n\n%s\n' "$content1" "$_OPERATOR_RESERVED_RULE" > "$findings_file" || {
                _groom_warn "cannot write $findings_file"; return 1; }

            # Launch revise pilot with the findings as @-file payload. Pilot
            # revises plan on disk; we detect via sha256.
            # mika#2077 — le motif vient du LANCEUR, pas d'ici. La phrase
            # d'avant — « revise pilot did not converge » — était une
            # AFFIRMATION DE CONTENU, et elle était fausse sur deux des trois
            # populations : une session tuée par un garde-fou et un pilote
            # jamais lancé n'ont rien refusé de réviser. Pire, « did not
            # converge » est le vocabulaire que l'enveloppe `PIPELINE FAILURE:`
            # de `:12602` réemploie, ce qui la rendait doublement plausible et
            # donc doublement coûteuse à mettre en doute : l'opérateur qui la
            # lisait ouvrait les findings de l'architecte et le plan, quand la
            # cause était en amont du pilote.
            #
            # `_groom_warn` reste l'unique écrivain de
            # `GROOM_LOOP_FAILURE_REASON` (« recording and warning in one
            # act ») : `_launch_revise_pilot` publie un DIAGNOSTIC, ce site en
            # fait un motif d'échec de boucle. Le repli nomme la fonction
            # plutôt que de deviner une cause.
            _launch_revise_pilot "$findings_file" || {
                _groom_warn "${REVISE_PILOT_HALT_DIAGNOSIS:-_launch_revise_pilot returned non-zero without publishing a diagnosis} — preserving $findings_file for forensics"
                return 1
            }

            # Plan revised. Invoke mika-arch second-pass on the revised plan,
            # continuing the architect session so findings stay in conversation
            # memory (per mika-arch-second-review session-continuity contract).
            echo "iterate_groom_loop: invoking mika-arch second-pass on revised plan" >&2
            # mika#2641 — MÊME patron de relance qu'au site after-ready.
            #
            # Deux `case` distincts, donc un seul corrigé se lirait exactement
            # comme deux : V6 épingle ce site séparément pour cette raison.
            local resp2_iter content2_iter verdict_iter attempt2i forensic2i="" explicit_iterate2i=0
            for attempt2i in 1 2; do
                local _pass_label2i="second-pass (after revise)"
                if [ "$attempt2i" -eq 1 ]; then
                    resp2_iter=$(_arch_ask_with_retry "mika-arch-second-review" "$plan_path" "$session_id") || {
                        _groom_warn "second-pass _arch_ask failed (after revise)$(_arch_ask_error_suffix)"
                        return 1
                    }
                else
                    _pass_label2i="second-pass retry (after revise)"
                    local retry2i; retry2i=$(_second_pass_retry_prompt "$plan_path") || {
                        _groom_warn "cannot build second-pass retry prompt after revise (mktemp failed, or the plan became unreadable — mika#2996)"
                        return 1
                    }
                    # Forme sûre sous `set -e` — voir le site after-ready.
                    local _retry2i_status
                    if resp2_iter=$(_arch_ask_with_retry "mika-arch-second-review" "$retry2i" "$session_id"); then
                        _retry2i_status=0
                    else
                        _retry2i_status=$?
                    fi
                    rm -f "$retry2i"
                    [ "$_retry2i_status" -eq 0 ] || {
                        _groom_warn "second-pass retry _arch_ask failed (after revise)$(_arch_ask_error_suffix)"
                        return 1
                    }
                fi
                content2_iter=$(printf '%s' "$resp2_iter" | jq -r '.content // empty' 2>/dev/null)
                [ -n "$content2_iter" ] || {
                    _groom_warn_empty_content "$_pass_label2i"
                    return 1
                }
                # Les deux tentatives préservées — voir le site after-ready.
                if [ -n "$forensic2i" ]; then
                    forensic2i="${forensic2i}

--- retry attempt ${attempt2i} ---

${content2_iter}"
                else
                    forensic2i="$content2_iter"
                fi
                verdict_iter=$(printf '%s' "$content2_iter" | _parse_verdict)
                # mika#2996 — voir le site after-ready. Deux `for` distincts,
                # donc un seul gardé se lirait exactement comme deux : la sonde
                # épingle ce site séparément pour cette raison.
                if _arch_disposition_refused; then
                    _groom_warn "the engine's disposition reader refused the second-pass response after an ITERATE revise (mika#2996) — \
no architect retry; the architect was not asked again"
                    _halt_groom_on_reader_refusal "second-pass-after-iterate" "second-review" "$forensic2i" "$session_id"
                    return 1
                fi
                local _trail_suffix_vi=""
                _disposition_was_fuzzy && _trail_suffix_vi=" (fuzzy)"
                local _attempt_marker_vi=""
                [ "$attempt2i" -gt 1 ] && _attempt_marker_vi="-after-retry"
                _trail_append "second-review" "$session_id" "${verdict_iter:-UNPARSED}${_trail_suffix_vi}${_attempt_marker_vi}"
                case "$verdict_iter" in
                    GROOMED|ESCALATE)
                        [ "$attempt2i" -gt 1 ] && echo "INFO: iterate_groom_loop: second-pass verdict recovered on retry after revise ($verdict_iter) — mika#2641" >&2
                        break
                        ;;
                esac
                # Une ITERATE explicite : voir le site after-ready.
                if printf '%s' "$content2_iter" | _second_pass_explicit_iterate; then
                    explicit_iterate2i=1
                    break
                fi
                if [ "$attempt2i" -eq 1 ]; then
                    _groom_warn "second-pass verdict UNPARSED (after an ITERATE revise); retrying _arch_ask once with a corrective prompt (mika#2641)"
                fi
            done

            local route2i="$verdict_iter"
            [ "$explicit_iterate2i" -eq 1 ] && route2i="ESCALATE"
            case "$route2i" in
                GROOMED)
                    echo "iterate_groom_loop: revised plan converged on GROOMED for $REPO#$ISSUE_NUM (session $session_id)" >&2
                    # mika#3118 — voir le bras after-ready. Les DEUX bras et pas
                    # seulement celui-là : les traces des deux incidents ne
                    # disent pas par lequel la convergence est passée, et une
                    # porte posée sur un seul laisserait l'autre entier.
                    _groom_plan_halt_gate "second-pass-after-iterate" "$forensic2i" "$session_id" || return 1
                    _write_canonical_callout "iterate-to-groomed" "$session_id" || \
                        echo "WARN: canonical_callout_failed — dispatch gate will reject next ready unless pilot organic write or operator-direct rescue fills the body callout" >&2
                    _cleanup_iterate_findings
                    GROOM_LOOP_FAILURE_REASON=""
                    return 0
                    ;;
                ESCALATE)
                    GROOM_LOOP_FAILURE_REASON="architect refused on second pass after an ITERATE revise"
                    _escalate_groom "second-pass-after-iterate" "$forensic2i" "$session_id" "$GROOM_HALT_CAUSE_VERDICT"
                    return 1
                    ;;
                *)
                    GROOM_LOOP_FAILURE_REASON="second pass (after an ITERATE revise) produced no parsable verdict line after ${attempt2i} attempts (initial + mika#2641 corrective retry) — the architect never emitted a 'Verdict:' line; this is an absence of signal, not an objection to the plan"
                    _escalate_groom "second-pass-after-iterate" "$forensic2i" "$session_id" "$GROOM_HALT_CAUSE_ARCHITECT_UNREADABLE"
                    return 1
                    ;;
            esac
            ;;
        ESCALATE)
            GROOM_LOOP_FAILURE_REASON="architect ESCALATE (first-pass)"
            _escalate_groom "first-pass" "$content1" "$session_id" "$GROOM_HALT_CAUSE_VERDICT"
            return 1
            ;;
        *)
            # This IS the double-UNPARSED terminal, not a safety net.
            #
            # `_parse_disposition` emits READY, ITERATE, ESCALATE or nothing, so
            # this arm fires on empty and on nothing else — and `disposition` is
            # empty here only when the retry loop above exhausted both attempts
            # without a parsable line. The loop does not `return 1` on that path;
            # it falls out of the `for` and lands here. Two comments claimed
            # otherwise until mika#1772 measured it (test-dispatch-lib.sh, case B
            # of the 2026-07-04 signature block).
            #
            # Returning 1 is right: two failed attempts at a verdict is a real
            # non-convergence. Only the naming was wrong. The reason below travels
            # to `tasks.result` (PR#2028) and is all the operator sees, so calling
            # the designed terminal an "invariant violation" sent them hunting a
            # bug in the loop instead of reading "the architect never emitted the
            # line, twice" — a re-kick repeats it, the retry has already run. That
            # is the mika#1772 defect class exactly, surviving its own fix at the
            # one site the fix believed unreachable.
            #
            # `$attempt` is read, not asserted: widening the retry envelope moves
            # this count with it.
            _groom_warn "first-pass disposition UNPARSED after ${attempt} attempts (initial + mika#1823 corrective retry) — the architect never emitted a parsable 'Disposition:' line"
            return 1
            ;;
    esac
}

# _label_to_type — Map GitHub issue label to conventional-commit type prefix.
# Uses the first matching label from a comma-separated list.
_label_to_type() {
    case "$1" in
        *enhancement*|*feature*) echo "feat" ;;
        *bug*)                   echo "fix" ;;
        *infrastructure*)        echo "chore" ;;
        *documentation*)         echo "docs" ;;
        *refactor*)              echo "refactor" ;;
        *test*)                  echo "test" ;;
        *)                       echo "chore" ;;
    esac
}

# ── PR origin marker (mika#2026) ──────────────────────────────────────────────
#
# The origin of a PR — produced by the autonomous loop, or opened by hand — had
# no instrument. The only existing trace, `tasks.metadata.$.claude_pilot.pr_url`,
# rides a four-link text channel (dispatch-lib discovers the PR → `PR: <url>` in
# RESULT → callback traverses mika-dev + task-engine → regex in dispatcher.rs →
# DB write). Measured 2026-08-30: 43 rows carry a `pr_url` across all repos since
# forever, and the five loop PRs merged 2026-08-27 (#2014–#2018) have none. That
# counter measures well-formed callbacks reaching the engine, not PRs the loop
# produced.
#
# The fix is not to harden four links of a channel that has no PR for a subject:
# the fact lives on the artefact. dispatch-lib — the producer — stamps the PR at
# the moment of production, in shell, never through the pilot's prompt (prompt
# enforcement is exactly what fails at loop substrate).
#
# Read side: `scripts/pr-origin-report.sh`. Absence of the label reads "unknown",
# never "by hand" — a default that looks like an answer is how an instrument lies.
MIKA_PR_ORIGIN_LABEL_COLOR="1d76db"

# Where the producer records the instant it first stamped anything. Absence of the
# label only becomes informative from that instant onward, so the reader needs it —
# and it must be a fact the producer wrote, not a date inferred from a file's mtime:
# `seed_support_dirs` rewrites the installed dispatch-lib.sh unconditionally on
# every daemon start (bundled_skills.rs, `std::fs::write` with no hash gate), so an
# mtime tracks the last restart, not the first stamp. Written exactly once; never
# refreshed, or the cut-off would walk forward and quietly re-open the blind window.
MIKA_PR_ORIGIN_EPOCH_FILE="${MIKA_HOME:-$HOME/.mika}/state/pr-origin-epoch"

# The closed vocabulary. It must stay in step with the reader's buckets in
# scripts/pr-origin-report.sh — a value the producer stamps but the reader does
# not know would vanish into "not-loop" or "unknown" without a word, which is the
# very silence this ticket exists to end. test_stamp_pr_origin.sh parses the
# reader and FAILS if the two drift.
MIKA_PR_ORIGIN_VALUES=(loop spawn manual)

# _stamp_pr_origin <repo> <pr_ref> [origin] — label a PR with its origin.
#
# `pr_ref` is anything `gh pr edit` accepts (URL or number). `origin` defaults to
# `loop`; the label applied is `origin:<origin>`.
#
# The label may not exist yet on repos outside `mika` (dispatch-lib also targets
# mika-cloud, mika-skills, mika-platform, none of which run mika's label-sync
# workflow), so a failed edit is retried once behind an idempotent `label create`.
#
# Returns 0 when the PR carries the label, 1 when it could not be applied — with
# a named line on stderr. Callers MUST invoke with `|| true`: a missing marker
# costs one `unknown` row in a report; it must never cost a dispatch.
_stamp_pr_origin() {
    local repo="$1" pr_ref="$2" origin="${3:-loop}" label known=0 v existing
    [ -n "$repo" ] && [ -n "$pr_ref" ] || return 0

    for v in "${MIKA_PR_ORIGIN_VALUES[@]}"; do
        [ "$origin" = "$v" ] && { known=1; break; }
    done
    if [ "$known" -ne 1 ]; then
        echo "pr_origin.unknown_value: refusing to stamp 'origin:${origin}' on ${repo} PR ${pr_ref} — not in the vocabulary the reader understands (${MIKA_PR_ORIGIN_VALUES[*]}); the PR would read as unclassified instead" >&2
        return 1
    fi

    label="origin:${origin}"

    # Two of the three callsites reach a PR they DISCOVERED on the branch rather
    # than created, and the orchestrator derives branch names with the same script
    # the loop uses. So a by-hand PR can be sitting on this branch already. Never
    # overwrite an origin someone else asserted: claim only an unclaimed PR.
    #
    # Every gh call here is bounded. One of the callsites is the crash/cancel exit
    # trap, whose job is to get RESULT back to mika-dev; a hanging GitHub API must
    # not delay the news that a dispatch died.
    existing=$(timeout 15 gh pr view "$pr_ref" --repo "senara-solutions/${repo}" \
        --json labels --jq '.labels[].name' 2>/dev/null | grep '^origin:' || true)
    if [ -n "$existing" ]; then
        if [ "$existing" = "$label" ]; then
            return 0
        fi
        echo "pr_origin.already_claimed: ${repo} PR ${pr_ref} already carries '${existing}'; not overwriting with '${label}'" >&2
        return 0
    fi

    if timeout 15 gh pr edit "$pr_ref" --repo "senara-solutions/${repo}" --add-label "$label" >/dev/null 2>&1; then
        _record_pr_origin_epoch
        return 0
    fi

    timeout 15 gh label create "$label" \
        --repo "senara-solutions/${repo}" \
        --color "$MIKA_PR_ORIGIN_LABEL_COLOR" \
        --description "Origin of this PR, stamped by its producer (mika#2026)" \
        >/dev/null 2>&1 || true

    if timeout 15 gh pr edit "$pr_ref" --repo "senara-solutions/${repo}" --add-label "$label" >/dev/null 2>&1; then
        _record_pr_origin_epoch
        return 0
    fi

    echo "pr_origin.stamp_failed: could not apply '${label}' to ${repo} PR ${pr_ref} — this PR will read as unclassified in scripts/pr-origin-report.sh" >&2
    return 1
}

# _record_pr_origin_epoch — write the first-stamp instant, exactly once.
#
# The reader treats "no origin label" as informative only from this instant on.
# Writing it here — in the producer, on the first successful stamp — makes the
# cut-off a fact someone recorded rather than a date someone guessed. Best-effort:
# a failure to record leaves the epoch undetermined, and an undetermined epoch
# makes the reader classify nothing, which is the safe direction.
_record_pr_origin_epoch() {
    [ -f "$MIKA_PR_ORIGIN_EPOCH_FILE" ] && return 0
    mkdir -p "$(dirname "$MIKA_PR_ORIGIN_EPOCH_FILE")" 2>/dev/null || return 0
    date -u +%Y-%m-%dT%H:%M:%SZ > "$MIKA_PR_ORIGIN_EPOCH_FILE" 2>/dev/null || true
    return 0
}

# _stamp_issue_seat <repo> <issue_num> <labels_csv> — claim the issue for the loop.
#
# Symmetric to _stamp_pr_origin (mika#2026), carried by the ISSUE and not the PR:
# the loop is a dispatch seat like ssc and mpc (webhook_dispatch.rs
# CURRENT_DISPATCH_SEAT), and until mika#2155 it was the only seat that never
# said so. `origin:loop` on the PR answers "who produced this artefact?" and is
# permanent; `dispatch:loop` on the issue answers "who is writing on this branch
# right now?" and lives exactly as long as the dispatch — see _release_issue_seat.
#
# `labels_csv` is the snapshot _set_up_worktree already fetched for its own
# #2012 gate — one `gh issue view` per dispatch (mika#2178), no second read
# inside this function. The engine's seat gate read GitHub separately and
# earlier, in Rust (executor.rs fetch_issue_labels_unless_pull_request), before
# it spawned this handler: a `dispatch:*` posed between that read and this one
# shows up here as owned_by_other. Passing the snapshot in also makes the
# function testable with the three label populations injected directly.
#
# Three outcomes, on that snapshot:
#   another dispatch:* present  → dispatch_seat.owned_by_other, NO write (AC3)
#   dispatch:loop present       → dispatch_seat.already_owned,  NO write (AC2)
#   no dispatch:* at all        → gh issue edit --add-label dispatch:loop
#
# This is NOT a second classifier. classify_dispatch_seat (Rust) knows the seat
# list, the empty seat, the multiple-seat case; this function answers one binary
# question — "may I write dispatch:loop here without covering someone's claim?"
# — and an unknown seat, an empty seat, or two seats all answer "no" for the
# same reason. Refusing the DISPATCH stays the engine's job (mika#2084, three
# sites upstream of dispatch-lib); a fourth refusal in shell is the drift #2084
# built one pure function to avoid.
#
# No `gh label create` fallback, unlike _stamp_pr_origin: dispatch:loop is a
# SEAT label whose vocabulary is guarded Rust↔YAML on mika (mika#2092). Creating
# it on the fly on mika-cloud / mika-skills / mika-platform would fabricate a
# seat outside that guard. On those repos the edit fails, `stamp_failed` says
# so, and the dispatch proceeds — the ticket puts other repos out of scope.
#
# The label is written as a literal, not `dispatch:${SEAT}`: rule L5 in
# scripts/check-canonical-tokens.sh ignores any label containing `$`, and the
# literal is what lets it confront this write with .github/labels.yml. That is
# a third copy of the word "loop" (Rust, YAML, shell) — Rust↔YAML is guarded by
# check-dispatch-seats-declared.sh, shell↔YAML by L5; transitivity holds.
#
# Returns 0 when the issue carries the label, 1 when it could not be applied —
# with a named line on stderr. Callers MUST invoke with `|| true`: the label is
# a signal for the other seats, not a barrier for this one (AC2).
_stamp_issue_seat() {
    local repo="$1" issue="$2" labels_csv="$3" seat_labels
    [ -n "$repo" ] && [ -n "$issue" ] || return 0

    seat_labels=$(printf '%s\n' "$labels_csv" | tr ',' '\n' | sed 's/^ *//;s/ *$//' \
        | tr '[:upper:]' '[:lower:]' | grep '^dispatch:' || true)

    if [ -n "$seat_labels" ]; then
        if [ "$seat_labels" = "dispatch:loop" ]; then
            echo "dispatch_seat.already_owned: ${repo}#${issue} already carries dispatch:loop; not re-stamping" >&2
            return 0
        fi
        echo "dispatch_seat.owned_by_other: ${repo}#${issue} carries '$(printf '%s\n' "$seat_labels" | paste -sd, -)'; refusing to stamp dispatch:loop — the engine's seat gate (mika#2084) is the authority on whether this dispatch may proceed" >&2
        return 1
    fi

    # Bounded: a hanging GitHub API must not hold the dispatch it merely announces.
    if timeout 15 gh issue edit "$issue" --repo "senara-solutions/${repo}" --add-label dispatch:loop >/dev/null 2>&1; then
        echo "dispatch_seat.stamped: ${repo}#${issue} labeled dispatch:loop" >&2
        return 0
    fi
    echo "dispatch_seat.stamp_failed: could not apply dispatch:loop to ${repo}#${issue} — other seats will not see this claim; dispatch proceeds" >&2
    return 1
}

# _release_issue_seat <repo> <issue_num> — end the loop's live claim (AC4).
#
# Decision (mika#2155 C-4): dispatch:loop is retired BEFORE the callback that
# lets mika-dev start the next dispatch on this ticket (`_deliver_callback`,
# ahead of `mika ask --task-complete`), and again at the head of the EXIT trap
# as the crash/cancel backstop. Two sites, one claim: the first successful
# release drops ISSUE_SEAT_CLAIMED, the second is then a no-op. Releasing after
# the callback instead would leave a window where the next dispatch reads a
# label its predecessor is about to remove, does not stamp (already_owned), and
# then runs unclaimed for its whole life — the seat gate disarmed by the very
# mechanism meant to arm it (review finding #2). Kept past the exit it would answer "who
# is writing on this branch?" with a name when nobody is: between a groom and
# its implement, between an open PR and its review, a human seat may take the
# branch, and a `dispatch:mpc` posed beside a stale `dispatch:loop` reads
# `multiple_seat_labels` and is refused — fail-closed, but one manual gesture
# per ticket for everyone. The permanent provenance is `origin:loop` on the PR.
#
# Unconditional once the dispatch went past its no-dispatch exits
# (ISSUE_SEAT_CLAIMED=1), whether or not THIS run's stamp succeeded: a
# dispatch:loop left by an earlier run that died without its EXIT trap
# (SIGKILL, host reboot) is stale, and this is where it heals — gating on
# "I stamped it" would keep that residue forever (the next run reads
# already_owned, does not stamp, and would therefore never release).
# dispatch:loop is the loop's label — nothing else writes it, so nothing else
# is being undone here. Never names any other dispatch:* label. Bounded: this
# runs in the exit trap, whose job is to get RESULT back to mika-dev.
_release_issue_seat() {
    local repo="$1" issue="$2"
    [ "${ISSUE_SEAT_CLAIMED:-0}" = "1" ] || return 0
    [ -n "$repo" ] && [ -n "$issue" ] || return 0
    if timeout 15 gh issue edit "$issue" --repo "senara-solutions/${repo}" --remove-label dispatch:loop >/dev/null 2>&1; then
        # The claim is over: the second site (callback, then exit trap) becomes
        # a no-op instead of a second, idempotent-but-pointless API call. On
        # failure the flag stays up so that later site retries once more.
        ISSUE_SEAT_CLAIMED=0
        echo "dispatch_seat.released: ${repo}#${issue} no longer carries dispatch:loop" >&2
        return 0
    fi
    echo "dispatch_seat.release_failed: could not remove dispatch:loop from ${repo}#${issue} — the claim outlives this dispatch until the next one on this ticket exits" >&2
    return 1
}

# _derive_recovery_pr_title — Compute a conventional-commit PR title for
# recovery-class PRs. Called by the recovery block (mika#1282 + mika#1396).
#
# For commit-pushed-no-pr: reads the impl commit subject from branch tip.
# For dirty-worktree: reads the plan file H1 or falls back to issue title.
#
# Args:
#   $1 — recovery class ("dirty-worktree" or "commit-pushed-no-pr")
#   $2 — worktree dir
#   $3 — repo name
#   $4 — issue number
#   $5 — labels (comma-separated)
#   $6 — issue title
#
# Outputs: PR title string to stdout
_derive_recovery_pr_title() {
    local recovery_class="$1"
    local wt_dir="$2"
    local repo="$3"
    local issue_num="$4"
    local labels="$5"
    local issue_title="$6"

    # mika#2492 widens this arm to `no-shipping-tail`: both classes reach here
    # with the pilot's own implementation commit at the branch tip, so its
    # subject is the right title for either. The other two callers (dirty-worktree,
    # and any fallback) are untouched.
    if [ "$recovery_class" = "commit-pushed-no-pr" ] || [ "$recovery_class" = "no-shipping-tail" ]; then
        local impl_subject
        impl_subject=$(git -C "$wt_dir" log -1 --format='%s' HEAD 2>/dev/null)
        if [ -n "$impl_subject" ]; then
            echo "$impl_subject"
            return
        fi
    fi

    # dirty-worktree or fallback: derive from plan H1 + labels
    local type_prefix
    type_prefix=$(_label_to_type "$labels")

    # Look for plan file
    local plan_file
    plan_file=$(find "$wt_dir/docs/plans" -name "*-${issue_num}-*-plan.md" 2>/dev/null | sort -r | head -1)

    if [ -n "$plan_file" ]; then
        local plan_h1
        plan_h1=$(head -5 "$plan_file" | grep -m1 '^# ' | sed 's/^# //')
        if [ -n "$plan_h1" ]; then
            # Check if H1 already has conventional-commit format
            if grep -qE -- '^(feat|fix|chore|docs|refactor|test|perf|ci)[:(]' <<<"$plan_h1"; then
                echo "$plan_h1"
                return
            fi
            echo "${type_prefix}: ${plan_h1} (${repo}#${issue_num})"
            return
        fi
    fi

    # Final fallback: issue title
    if grep -qE -- '^(feat|fix|chore|docs|refactor|test|perf|ci)[:(]' <<<"$issue_title"; then
        echo "$issue_title"
        return
    fi
    echo "${type_prefix}: ${issue_title} (${repo}#${issue_num})"
}

# _rescue_diff_carries_work — does the captured diff carry any actual work?
#
# mika#2157. The rescue net used to write `Closes #N` unconditionally, without
# ever looking at what it had captured. A grooming worktree contains, at
# minimum, dispatch-lib's own side effect: two lines appended to
# `.claude/groom-verdict-trail.log` by `_append_groom_verdict_trail`. Wrapped
# into a PR carrying `Closes #N`, that is an instruction GitHub executes
# AUTOMATICALLY on merge — while the two protections around it (`--draft` and
# `<!-- rescue-pipeline-verified: no -->`) are both revocable by a single human
# gesture. The asymmetry sat on the wrong side; this predicate moves it back.
#
# The incident-artefact list below is not an intuition: it is the union of the
# two places dispatch-lib ALREADY declares "this is mine, not the pilot's work" —
#   * `_clean_worktree_for_rebase` Tier 2 (four surgical resets: the groom trail,
#     `.iterate/`, `docs/plans/`, `.claude/commands/`), and
#   * the rescue commit's own `git add -A` exclusions (`.claude/commands/`,
#     `.claude/claude-pilot.json`, `.claude/settings.local.json` — built by
#     dispatch-lib since mika#3030, no longer copied —, `.claude/*.local.*`),
#     whose NOTE line already calls them "scaffold paths".
# A path the rebase overwrites, or that the rescue refuses to stage, cannot be a
# deliverable.
#
# mika#2144 closed the drift mika#2157 R3 could only warn about: the FOUR patterns
# shared with the Tier 2 now live at one site, `_is_scaffold_path`, which this
# function and the Tier 3 classifier both consume. What remains local below is the
# pair that comes from the SECOND authority only (`.claude/claude-pilot.json`,
# `.claude/*.local.*`) — deliberately not promoted, see its own note. So two
# spellings of the notion survive, not three: this classifier and the Tier 2's
# four reset COMMANDS, which are irreducible (they do not classify, they restore
# to HEAD). A source scan in test-dispatch-lib.sh holds the single site.
#
# The list is deliberately CLOSED and SHORT: any path not listed counts as work.
# Every path added here takes weight away from the net in its useful case, so an
# extension must arrive with its symmetric test.
#
# Base is the INTERSECTION of the two diff forms, and mika#3038 is the reason it
# is not either one of them alone. The question this function asks is "what does
# this branch ADD to `origin/main`", and neither form answers it by itself:
#
#   * THREE dots, `origin/main...HEAD` — what the branch introduces since the
#     merge base. Was this function's sole base until mika#3038. A squash merge
#     puts the branch's CONTENT on main without making any branch commit an
#     ancestor of it, so the merge base does not move and this set shows the
#     already-merged work all over again. That is how four rescue drafts — #2197,
#     #2702, #2899, #3034 — read `carries-work` and wrote `Closes #N` on branches
#     whose tree was byte-identical to main's.
#   * TWO dots, `origin/main HEAD` — how the head differs from main's tip, the
#     form `_ac6_verbatim_stats_block` takes. Alone it fails in the other
#     direction, and fails OPEN: on a branch that is merely BEHIND, main's own
#     newer files are reported as differences, so a branch adding nothing reads
#     `carries-work`.
#
# A path that is in both sets is a path this branch introduced AND that main's
# tip does not already have — which is exactly the definition being sought. The
# intersection is therefore not a belt-and-braces precaution; each form on its
# own is wrong on a population this repo produces, and they are wrong on
# different ones.
#
# Its sister `_branch_tree_equals_main` answers the stronger question — does the
# branch add anything AT ALL — on tree SHAs, and the rescue consults it first. It
# is not a substitute: a branch can add one real file and nine merged ones, and
# the marker on the draft that then opens has to say `carries-work` while naming
# only the one. Which is V7 of the suite, and the #3016 case in the ticket.
#
# `core.quotePath=false` + `-z` is load-bearing, not hygiene. Under git's default
# `core.quotePath=true`, ANY path holding a non-ASCII byte comes back wrapped in
# double quotes with octal escapes — `"docs/plans/\303\251tude-plan.md"` — which
# matches none of the `case` patterns below, falls through to `*)`, and returns
# "carries work". That is a fail-OPEN on exactly the input this repo produces
# every day: its plans, logs and tickets are written in French. Reading the list
# NUL-delimited and unquoted is what makes the classifier see the real path.
# (Process substitution rather than `$(...)`: bash drops NUL bytes inside command
# substitution, which would splice every path into one unmatched blob.)
#
# Args: $1 — worktree dir
# Returns: 0 when the diff holds at least one non-incident path.
#          1 in EVERY other case — fully-incident diff, empty diff, or a diff
#          that could not be measured (no fetched `origin/main`, broken repo).
#          Fail-closed is the ticket's own argument applied to its own fix:
#          erring toward `Refs` leaves a ticket open for an operator to close by
#          hand — visible, reversible, one line in a list. Erring toward
#          `Closes` is a silent closure nobody measures. A measurement failure
#          does not get to land on the automatic side.
_rescue_diff_carries_work() {
    local wt_dir="$1" f
    # Canal de retour interne de `_is_scaffold_path`, tenu local pour la raison
    # écrite sur `_residue_is_scaffold_only` : il ne fait pas partie du contrat de
    # cette fonction, qui ne rend qu'un code de sortie.
    local _SCAFFOLD_PATH_CLASS=""

    # Guard mirrored from _clean_worktree_for_rebase, for its stated reason:
    # `git -C ""` silently operates on the dispatch process CWD — a live
    # checkout. An empty $wt_dir would therefore measure the WRONG tree, and if
    # that tree happens to carry real work the answer lands fail-OPEN, which is
    # the one direction this ticket forbids. Not reachable on today's paths
    # (both recovery classes derive from a real worktree), but this is a
    # sourceable primitive: fail closed.
    if [ -z "$wt_dir" ] || ! git -C "$wt_dir" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        return 1
    fi

    # mika#3038 : le set « diffère de la tête de main », lu UNE FOIS avant la
    # boucle plutôt qu'un `git diff` par chemin — un vol dont la branche porte
    # 900 fichiers paierait sinon 900 invocations de git pour une réponse que ce
    # seul appel contient déjà.
    #
    # `tr '\0' '\n'` parce que le témoin est interrogé par `grep -qxF`, qui est
    # ligne à ligne. Un chemin contenant un saut de ligne littéral serait donc
    # scindé et ne s'apparierait plus — et cette perte tombe du bon côté :
    # l'appariement manqué fait `continue`, le chemin compte comme échafaudage,
    # la réponse va vers `Refs`. Fail-closed, comme le reste de cette fonction.
    local _vs_main
    _vs_main=$(git -C "$wt_dir" -c core.quotePath=false diff --name-only -z origin/main HEAD 2>/dev/null | tr '\0' '\n')

    while IFS= read -r -d '' f; do
        [ -n "$f" ] || continue
        # L'intersection de mika#3038 : ce chemin, la branche l'a introduit
        # depuis la base de fusion (la boucle), ET la tête de main ne l'a pas
        # déjà (ce témoin). Un `-qxF` et non un `-q` : sans l'ancrage de ligne
        # entière, `src/a.rs` s'apparierait sur `src/a.rs.orig`, et sans le `-F`
        # un chemin portant un point s'apparierait sur ses voisins.
        #
        # Here-string et jamais `printf … | grep -q` (mika#2055) : `grep -q`
        # sort au premier appariement et ferme le tube, le producteur prend
        # SIGPIPE, rend 141, et sous le `pipefail` des handlers qui sourcent ce
        # fichier ce 141 devient le statut du pipeline.
        grep -qxF -- "$f" <<<"$_vs_main" || continue
        # mika#2144: les deux motifs qui ne viennent PAS du Tier 2 restent locaux,
        # avec leur provenance. Ils sortent de la SECONDE autorité de cette
        # fonction — les exclusions `git add -A` du commit de rescue — et les
        # fondre dans `_is_scaffold_path` élargirait la liste que le Tier 3
        # consulte à des chemins que le Tier 2 ne remet PAS à HEAD : on cesserait
        # de stasher du contenu sans l'avoir jamais restauré (mika#2144 R5).
        case "$f" in
            .claude/claude-pilot.json) continue ;;
            .claude/*.local.*)         continue ;;
        esac
        # Les quatre motifs communs au Tier 2 ont un site de déclaration unique.
        _is_scaffold_path "$f" || return 0
    done < <(git -C "$wt_dir" -c core.quotePath=false diff --name-only -z origin/main...HEAD 2>/dev/null)
    return 1
}

# ─────────────────────────────────────────────────────────────────────────────
# _rescue_touches_tracked_tree — would this PR publish anything the repo knows?
#
# mika#2503. PR #2502 (impl of #2497) carried 28 files — `.v1probe/Cargo.toml`,
# `.v1probe/src/lib.rs` and the whole of `.v1probe/target/` — and zero
# implementation: a scratch probe crate the pilot built, auto-committed by the
# mika#1282 rescue and opened as a draft PR. QA blocked it 7/7. #2486 was the
# same mechanism the day before.
#
# THE QUESTION, and there is exactly one: does the content this PR would publish
# touch at least one place the repository already knows about? Take the FIRST
# SEGMENT of every path in the diff; if any of them exists in the reference
# tree's top level, answer yes.
#
#   .v1probe/Cargo.toml, .v1probe/src/lib.rs  -> `.v1probe`, absent  -> NO
#   crates/mika-agent/src/foo.rs              -> `crates`,   present -> yes
#   crates/mika-newthing/src/lib.rs (new)     -> `crates`,   present -> yes
#   docs/plans/...-plan.md                    -> `docs`,     present -> yes
#
# THE REFERENCE TREE IS origin/main, NEVER HEAD — and this is the one detail
# that decides whether the fix works at all. This predicate is consulted AFTER
# the rescue commit, so `git ls-tree --name-only HEAD` CONTAINS `.v1probe`: the
# rescue itself just put it there. Measured 2026-09-23 on the founding case: the
# HEAD form answers "yes" and the whole fix is INERT while passing every local
# test. Same base as the diff, which is also what keeps the two halves of the
# measurement consistent. The merge-base was considered and rejected: a
# first-level directory born on main after this branch left (`site/`, say) would
# be unknown to it, and a pilot legitimately working there would be refused.
#
# WHY PER-SEGMENT AND NOT "a crate not declared in the workspace". That second
# formulation is true of #2502 but Cargo-specific, and dispatch-lib is deployed
# in four repos not all of which are Rust workspaces. It is also more fragile: a
# pilot that writes a legitimate crate and forgets to declare it would have its
# implementation refused. Asking only "is this first segment known" requires no
# language knowledge, which is what lets this half travel where the `.gitignore`
# half cannot.
#
# FAIL-OPEN, WHICH IS THE INVERSE OF ITS IMMEDIATE NEIGHBOUR ABOVE, DELIBERATELY.
# `_rescue_diff_carries_work` is fail-CLOSED because its expensive error is an
# automatic ticket closure nobody measures. This one's expensive error is
# blocking the loop's NOMINAL path — `no-shipping-tail` (mika#2492) goes through
# the same `if` — and, worse, the asymmetry of the underlying loss:
#   * refusing real content is an IRREVERSIBLE loss of implementation (it exists
#     in one place only, and `_set_up_worktree` force-removes the worktree on the
#     next dispatch). That is the defect mika#1282 exists to prevent.
#   * rescuing scratch is a phantom PR: QA blocks it, an operator closes it.
#     Reversible, and it is the state of the world today.
# Two neighbouring predicates, two polarities; each states its own reason at its
# own site, or a reviewer "harmonizes" whichever one they are moving.
#
# It does NOT compose with `_rescue_diff_carries_work`'s incident list
# (`.claude/groom-verdict-trail.log`, `.iterate/`, `docs/plans/`, ...). One
# question per predicate; and on the measured case no incident path is in play,
# so composing would change nothing while making the two inseparable.
#
# Args: $1 — worktree dir
# Returns: 0 (open the PR) when at least one first segment is known to the
#          reference tree, AND in every case the answer cannot be measured:
#          empty/unreadable worktree, no fetched origin/main, empty reference
#          tree, empty diff.
#          1 (refuse) only on a positive measurement that nothing is known.
_rescue_touches_tracked_tree() {
    local wt_dir="${1-}" f seg

    # Same guard, same reason, as `_rescue_diff_carries_work`: `git -C ""`
    # silently operates on the dispatch process CWD — a live checkout — so an
    # empty $wt_dir would measure the WRONG tree. There it must fail closed;
    # here it must fail open. Same hazard, opposite safe answer.
    if [ -z "$wt_dir" ] || ! git -C "$wt_dir" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        return 0
    fi

    # The reference tree's top level. Unreadable or empty (no fetched
    # origin/main, degenerate empty-tree commit) => nothing can ever match =>
    # open, rather than refuse every PR in the repo.
    local _tree
    _tree=$(git -C "$wt_dir" ls-tree --name-only origin/main 2>/dev/null) || return 0
    [ -n "$_tree" ] || return 0

    # `core.quotePath=false` + `-z` for the reason written on
    # `_rescue_diff_carries_work`: under git's default, any path holding a
    # non-ASCII byte comes back quoted with octal escapes, and this repo's plans
    # and tickets are written in French every day. (Process substitution rather
    # than `$(...)`: bash drops NUL bytes inside command substitution, which
    # would splice every path into one blob.)
    local _measured=0
    while IFS= read -r -d '' f; do
        [ -n "$f" ] || continue
        _measured=1
        seg="${f%%/*}"
        # A file at the repo root has itself as its first segment.
        # Here-string, never `printf … | grep -q` (mika#2055): `grep -q` exits at
        # the first match and closes the pipe, the producer takes SIGPIPE and
        # exits 141, and under the `pipefail` this library is sourced into that
        # 141 becomes the pipeline's status — so a segment that IS known would
        # read as unknown, which is the exact direction that refuses a real
        # implementation. A here-string has no pipeline and no SIGPIPE.
        if grep -qxF -- "$seg" <<<"$_tree"; then
            return 0
        fi
    done < <(git -C "$wt_dir" -c core.quotePath=false diff --name-only -z origin/main...HEAD 2>/dev/null)

    # An empty diff is not a positive measurement that the content is scratch —
    # there is no content. Open (and the gate's other terms decide).
    [ "$_measured" = "1" ] || return 0
    return 1
}

# ─────────────────────────────────────────────────────────────────────────────
# _branch_tree_equals_main — cette branche apporte-t-elle QUELQUE CHOSE à main ?
#
# mika#3038. Quatre drafts de secours depuis le 2026-09-04 (#2197, #2702, #2899,
# #3034) se sont ouvertes sur une tête dont l'arbre est OCTET POUR OCTET celui
# d'`origin/main`. Toutes portaient `rescue-diff: carries-work`, toutes moins de
# 20 minutes après le merge d'une PR de leur propre branche, toutes fermées à la
# main par l'opérateur. Sur #3034 GitHub affichait `+953 −23` pendant que
# `d97b53bdf^{tree}` était exactement `d7de73137^{tree}`.
#
# L'ILLUSION VIENT DU SQUASH, et c'est tout le ticket. Un merge par squash pose
# sur `main` un commit dont le CONTENU est celui de la branche, sans qu'aucun
# commit de la branche en soit un ancêtre. La base de fusion reste donc là où
# elle était avant le merge, et la forme à trois points montre à nouveau
# l'intégralité du travail déjà mergé. L'arbre ne se laisse pas tromper : il est
# le contenu, pas l'histoire.
#
# LE PRÉDICAT EST SUR L'ARBRE, PAS SUR LE DIFF, et c'est ce qui le rend court.
# Deux SHA d'arbre égaux, c'est la preuve que tout fichier de cette tête est
# déjà dans main, à l'octet : aucune liste de chemins à classer, donc aucune
# liste à tenir à jour, et aucune question de quoting — le défaut
# `core.quotePath=true` qui oblige sa voisine du dessus à lire le diff en `-z`
# n'a pas de prise sur un SHA.
#
# LE FETCH EST LOAD-BEARING, PAS DE L'HYGIÈNE. La population mesurée est
# exactement celle où le merge a eu lieu PENDANT le vol : la ref de suivi
# `origin/main` du checkout partagé date alors d'avant ce merge, et la
# comparaison rendrait « différents » sur la seule population qui compte.
# `_fetch_main_ref_once` la rafraîchit, une fois par dispatch.
#
# TROIS ISSUES, et l'indéterminée est NOMMÉE plutôt que choisie par défaut —
# même contrat que `_remote_branch_exists` (mika#2626), même règle maison « un
# signal qu'on ne peut pas lire n'est jamais un terme satisfait » (mika#2277) :
#
#   rend | sens
#   ---- | --------------------------------------------------------------------
#   0    | MESURÉ ÉGAL — cette tête n'apporte rien à `origin/main`
#   1    | MESURÉ DIFFÉRENT — elle apporte quelque chose
#   2    | INDÉTERMINÉ — `origin/main` absente, dépôt illisible, $1 vide
#
# Les deux appelants traitent `2` en retombant sur le comportement d'avant ce
# ticket, et le DISENT en une ligne (la sœur juste en dessous). C'est le
# fail-closed de l'AC4, et sa direction est l'inverse de celle de
# `_rescue_diff_carries_work` pour une raison et une seule : ce correctif-ci
# RETIRE une draft. Une mesure ratée ne doit donc jamais la retirer — elle doit
# rendre la main au comportement courant, qui est visible et réversible.
#
# Le garde sur $1 vide a la raison écrite sur ses deux voisines : `git -C ""`
# opère silencieusement sur le CWD du process de dispatch — un checkout vivant.
# Mesurer le MAUVAIS arbre ici rendrait « égal » sur un arbre qui n'est pas
# celui de la branche, c'est-à-dire retirerait une draft légitime.
#
# Args: $1 — worktree dir
# Returns: 0 égal, 1 différent, 2 indéterminé (jamais 0 sur une mesure ratée).
_branch_tree_equals_main() {
    local wt_dir="${1-}" _head_tree _main_tree
    [ -n "$wt_dir" ] || return 2
    git -C "$wt_dir" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 2
    _fetch_main_ref_once "$wt_dir"
    # `--verify` plutôt qu'un `rev-parse` nu : sans lui git rend la chaîne
    # inchangée avec un rc non nul, et un `|| return 2` qui lit la chaîne
    # confondrait « ref absente » avec « SHA ». Les deux lectures sont gardées
    # par leur rc ET par la non-vacuité ci-dessous.
    _head_tree=$(git -C "$wt_dir" rev-parse --verify 'HEAD^{tree}' 2>/dev/null) || return 2
    _main_tree=$(git -C "$wt_dir" rev-parse --verify 'origin/main^{tree}' 2>/dev/null) || return 2
    [ -n "$_head_tree" ] && [ -n "$_main_tree" ] || return 2
    [ "$_head_tree" = "$_main_tree" ]
}

# _fetch_main_ref_once — rafraîchir `origin/main`, une fois par dispatch.
#
# mika#3038. `fetch origin main` NOMMÉMENT, jamais `fetch --prune origin` nu :
# ce dernier fetche toutes les branches du dépôt et mute les refs de suivi du
# common dir, partagé par tous les worktrees du checkout, donc il toucherait
# aussi celles des dispatches en vol. Le raisonnement complet vit sur
# `_remote_branch_exists`, qui l'a écarté pour les mêmes raisons.
#
# Une seule tentative par dispatch, et le drapeau est armé AVANT le fetch : un
# distant injoignable ne doit pas faire payer un aller-retour réseau à chacun
# des deux appelants. Un fetch raté ne se signale pas ici — il laisse la ref
# telle qu'elle est, et c'est l'appelant qui rend 2 s'il n'a rien à lire.
_MAIN_REF_FETCHED=0
_fetch_main_ref_once() {
    # Forme `if` et non `[ … ] && return 0`, pour la raison mesurée sur
    # `_push_branch` : sous le `set -e` où les handlers sourcent ce fichier, une
    # telle chaîne devient le rc de la fonction si un éditeur la déplace en
    # dernière commande. La forme `if` retire la question au lieu de la faire
    # dépendre de la position de la ligne.
    if [ -z "${1-}" ]; then return 0; fi
    if [ "$_MAIN_REF_FETCHED" = "1" ]; then return 0; fi
    _MAIN_REF_FETCHED=1
    git -C "${1-}" fetch --quiet origin main 2>/dev/null || true
}

# La ligne unique de l'AC4 de mika#3038 : quand la comparaison d'arbres n'a pas
# pu se mesurer, le comportement d'avant ce ticket reste en place ET le résultat
# le dit.
#
# ELLE VA DANS LE RESULT, pas seulement sur stderr, et c'est la même doctrine
# que les lignes `Remote-probe:` et `Stale-ref:` de `_push_branch` : le stderr
# d'avant-pilote est structurellement perdu sur un dispatch qui réussit (classe
# mika#2050, Signaux M et Q), parce que `spawn_long_running_exec` ne lit son
# `Stdio::piped()` que dans `if !status.success()`. Une surface que personne ne
# lit reproduirait le défaut qu'on vient de citer.
#
# UNE SEULE FOIS PAR DISPATCH. Les deux sites de consultation peuvent tomber sur
# l'issue indéterminée dans le même dispatch — `_push_branch` puis le secours de
# fin de vol —, et deux lignes identiques dans le callback se liraient comme
# deux incidents distincts.
_TREE_COMPARE_UNDETERMINED_NOTED=0
_note_tree_compare_undetermined() {
    if [ "$_TREE_COMPARE_UNDETERMINED_NOTED" = "1" ]; then return 0; fi
    _TREE_COMPARE_UNDETERMINED_NOTED=1
    echo "tree_compare.undetermined: could not compare HEAD to origin/main — pre-mika#3038 behaviour in force" >&2
    RESULT="${RESULT}
Tree-probe: HEAD could not be compared to origin/main (ref absent or repository unreadable) — the pre-mika#3038 behaviour is in force (mika#3038)"
}

# ─────────────────────────────────────────────────────────────────────────────
# AC4 CENSUS — every reader of `STATUS = success` in this file (mika#2631)
#
# `STATUS = success` means "the pilot's session CONCLUDED". It does not mean "the
# pilot DELIVERED": a pilot that hands its turn back before committing — the
# cpp#267 shape, measured on pilot `bb9163e1`, 2026-10-01 — concludes in
# `success` with its pipeline truncated. Exactly three sites read that literal,
# and the question put to each is: does it carry the premise "concluded =
# complete", and does that premise have a CONSEQUENCE?
#
# | site | reading | verdict |
# |---|---|---|
# | `_rescue_compound_traversal` | `success` ⇒ nothing was truncated | THE DEFECT — fixed below |
# | `_pilot_had_no_shipping_tail` | `success` ⇒ the session concluded | named, deliberately NOT fixed |
# | mika#940 Unit 1 | `success` ⇒ do not re-classify a failure | named, no defect |
#
# WHY #2 IS NOT FIXED — a measured refusal, not an oversight. It does carry the
# premise: on the founding incident `dev-pilot` + shipping tail `absent` +
# `success` reads TRUE while the work was truncated. Conjoining the same stamp
# there would be a REGRESSION. It would change nothing in the class computation
# (the stamp is tested FIRST there, so the class is already `dirty-worktree`),
# and it would be ACTIVE on the mika#940 Unit 1 guard, whose term is written
# `! _pilot_had_no_shipping_tail`: that term would flip to true and the guard
# would write
#
#   "PIPELINE FAILURE: … Pipeline truncated before git push + gh pr create."
#
# — a FALSE sentence for a `dirty-worktree` rescue (dispatch-lib is opening the
# PR at that very moment), plus a SECOND `PIPELINE FAILURE:` line on a RESULT
# that already carries one. We would trade a false marker for a false sentence.
#
# What keeps #2 correct is therefore the ORDER OF INSTRUCTIONS, in two places:
# the `RESCUED_DIRTY_WORKTREE` branch precedes the `_pilot_had_no_shipping_tail`
# branch in the `RECOVERY_CLASS` computation, and the `PIPELINE FAILURE:` arm
# precedes the `elif _pilot_had_no_shipping_tail` arm in the Unit 3
# classification. An order is an EMERGENT property — inverting either would make
# no decision wrong in any existing case and would reopen this ticket in silence
# — so both are pinned structurally by T15p in
# `tests/test_rescue_pipeline_verified.sh`.
#
# WHY #3 IS NOT A DEFECT. Its claim is conditioned on `PRE_RUN_HEAD !=
# POST_RUN_HEAD` AND on `! _pilot_had_no_shipping_tail`, and on the
# `dirty-worktree` class the rescue has already written its own `PIPELINE
# FAILURE: … HEAD unchanged — dirty worktree detected and auto-committed` line.
# The truncation is already named; this guard staying silent produces neither a
# false green nor a false sentence.
#
# And `rescue-pipeline-verified`, which AC4 names explicitly, reads no `STATUS`
# at all: its six terms reach it only through term 0, whose sole reader of
# `STATUS` is `_rescue_compound_traversal`. Fixing the classifier fixes the
# marker with no further change — which is what keeps this correction small.
#
# This table is the Fire-Disposition allowlist, and it is compared IN BOTH
# DIRECTIONS by T15p's sibling T15o: a reader absent from it reddens the build,
# and so does an entry whose site was renamed or removed. When it fires on a
# FOURTH site, the resolution is to give that site a verdict, never to lengthen
# the list — "unclassified" is not a verdict (mika#2201).
# ─────────────────────────────────────────────────────────────────────────────

# _rescue_committed_in_the_pilots_place — did dispatch-lib commit FOR the pilot?
#
# mika#2631. True when the dirty-worktree rescue staged and committed content the
# pilot wrote and never committed itself.
#
# THE FACT IS PAST, AND THAT DECIDES THE WHOLE DESIGN. The ticket names the
# condition as "HEAD unchanged + dirty worktree", but by the time this is asked —
# from `dispatch_claude_pilot`, after the rescue commit and after `_push_branch` —
# both halves have DISAPPEARED from measurable state: the rescue advanced
# `POST_RUN_HEAD` onto its own commit, so `PRE_RUN_HEAD != POST_RUN_HEAD` is now
# TRUE, and it staged everything, so the tree is now CLEAN. A predicate that went
# back to `git status` or compared the two SHAs would read the exact opposite of
# the fact it is after. The only surviving trace is the stamp, written by its
# PRODUCER at the two auto-commit sites in `_rescue_dirty_worktree` — the motif
# this file already carries for `PILOT_SHIPPING_TAIL` (mika#2492), `origin:loop`
# (mika#2026), `closing_pr_closed_unmerged` (mika#2242) and `qa_review_pr_target`
# (mika#2368). T15k asserts those three facts on a real fixture rather than
# trusting this paragraph.
#
# NOT `RECOVERY_CLASS`, which would be the tempting read. Two reasons: it is a
# `local` of `dispatch_claude_pilot`, so reading it here would work only through
# bash's DYNAMIC SCOPE — the fragility this file already refused once, when
# mika#2496 chose to pass `"${LABELS:-}"` as an ARGUMENT to its three launch
# sites "never by dynamic scope"; and it is DERIVED from this very stamp, so
# reading the derivation rather than the fact adds a link that can diverge for no
# gain.
#
# TWO PRODUCERS, ONE FACT. The HEAD-advanced side has its own auto-commit: the
# mika#1383 Phase A trailing-content rescue. A pilot that commits part of its
# work, leaves the rest dirty and hands the turn back gets that rest committed by
# dispatch-lib — "in the pilot's place" exactly as AC1 means it — and the class
# then reads `commit-pushed-no-pr`. Phase A stamps `RESCUED_TRAILING_CONTENT=1`
# on its commit, and either stamp makes the traversal measure. Pinned by T15r,
# which drives the real `_post_flight_recovery`.
#
# The EMPTY `wip(mika#1383)` marker stays OUT, and AC1's parenthesis must not be
# read as sweeping it in. That commit carries no content: the pilot committed
# all of ITS OWN work, the marker exists only to arm guard 2 of
# `self-dev-webhook-qa`, and only `gh pr create` failed. Measuring the traversal
# there would bite a pilot that finished correctly, i.e. part of the nominal
# traffic under another name. Pinned by T15q.
#
# Exact, like the shipping-tail stamp test in `_pilot_had_no_shipping_tail`
# (spelled differently here on purpose: T5 of `test-dispatch-lib.sh` counts that
# stamp's readers): the scaffold-only path sets `0`, the two hook-failure paths
# leave it unset, and dev-groom never sets either stamp. Anything unreadable,
# empty or `0` leaves today's behaviour — which is the fail-safe direction here,
# since not measuring is the prior state and never a new permission.
_rescue_committed_in_the_pilots_place() {
    [ "${RESCUED_DIRTY_WORKTREE:-}" = "1" ] || [ "${RESCUED_TRAILING_CONTENT:-}" = "1" ]
}

# ─────────────────────────────────────────────────────────────────────────────
# _rescue_compound_traversal — was the compound decision traversed? (mika#2563)
#
# Classifies, and classifies ONLY. The disposition — whether an `absent` verdict
# refuses the green light — belongs to `_rescue_require_compound_traversal`
# below. Same split as mika#2249/#2420: the detection is unconditional, only the
# consequence is gated, so a disarmed deployment still MEASURES and still writes
# its marker. A detector whose silence is indistinguishable from a healthy fleet
# is the mika#2205 class, and a disarmed term that computed nothing would be it.
#
# WHAT IT REFUSES TO ASK, and this is the ticket's central rectification.
# mika#2563's remedy 2 reads "require `docs/solutions/*.md` as soon as
# SOURCE_BUCKET is non-empty". Measured over the last 100 `--first-parent`
# merges of `origin/main`: 93 carry source and 66 of those — 71 % — carry no
# `docs/solutions/` at all. That is the REGIME, not a defect: `/ce:compound` is
# not on the loop's nominal path (`_detect_plan_on_branch` overrides every
# groomed ticket to `/ce-work <plan>`, whose perimeter excludes the shipping
# tail), so the 29 % that do carry a learning got it from their PLAN. A term
# written that way would refuse two thirds of the nominal traffic through
# `_measure_pipeline_verified`'s term 5, flip every rescue to
# `rescue-pipeline-verified: no`, and stop the drain.
#
# So the predicate is on the TRUNCATION, never on the absence of a file. The
# defect mika#2563 actually measured is a FALSE GREEN: #2556 carries
# `<!-- rescue-pipeline-verified: yes -->` — "the local pipeline is complete" —
# while its pilot was killed at 151/150 turns. None of the five existing terms
# reads `STATUS`. The sentence that condemns that sits thirty lines away in
# `_pilot_had_no_shipping_tail` (mika#2492), written for the CLASSIFICATION and
# never applied to the MARKER:
#
#   "Truncated work must not be presented as complete just because its
#    perimeter had no shipping tail."
#
# That sentence has a SECOND application, and mika#2631 is it: the premise still
# fails when the pilot DID conclude. CONCLUDING IS NOT DELIVERING. A pilot that
# launches its reviewers, writes "waiting on them" and hands the turn back closes
# in `success` with nothing committed; the rescue commits for it, and this term
# used to call that complete. Truncated work must not be presented as complete
# just because its SESSION reached an end either.
#
# Four values, and they are a WIRE FORMAT — they land in a PR-body marker
# `<!-- compound-traversal: … -->` (mika#2201). One definition site; the set is
# pinned by the T15 suite.
#
#   not-applicable    — the session concluded AND committed its own work.
#                       Nothing was truncated, so there is nothing for this term
#                       to say. This is the 71 % above, and D3:
#                       `no-shipping-tail` is the NOMINAL route and carries
#                       `success` by construction
#                       (`_pilot_had_no_shipping_tail` requires it), so it never
#                       lands here. mika#2631 added the second half of that
#                       condition: a concluded session whose work was committed
#                       BY THE RESCUE is measured like a truncated one — see
#                       `_rescue_committed_in_the_pilots_place` above, and the
#                       AC4 census next to it for why the premise "concluded =
#                       complete" is false on exactly that population.
#   attested-solution — the diff `origin/main...HEAD` carries a
#                       `docs/solutions/**/*.md`: the decision "there is a
#                       lesson" was taken AND executed.
#   attested-trailer  — a commit of `origin/main..HEAD` carries an anchored
#                       `Compound: none <reason>` trailer: the decision "there
#                       is no lesson" was taken AND said. Shape borrowed from
#                       `Pipeline-Exempt:` in the same ecosystem — anchored, and
#                       the reason MANDATORY. No bare form: this trailer is born
#                       today and carries no backward compatibility.
#   absent            — neither. The session was cut short and nothing says the
#                       decision was reached.
#
# FAIL-CLOSED (D7). An unreadable git, an absent `origin/main`, an empty
# worktree dir — each yields `absent`, never a satisfied term. Same asymmetry
# mika#2354 already arbitrated on this very body: one `no` too many costs a
# visible, reversible operator gesture; one `yes` too many opens the review on
# incomplete work.
#
# CALLED TWICE PER DISPATCH, and that is forced rather than sloppy: the callsite
# invokes `_measure_pipeline_verified` inside `$(…)`, i.e. in a SUBSHELL, so a
# global written there could not reach the body composer. Two calls of a pure
# function of (`STATUS`, the two rescue stamps, worktree state) cannot diverge
# — nothing between them mutates any of them — and the alternative, a second
# classification written at the callsite, is the duplicated-predicate class this
# file has had to undo before. The stamps joined that list in mika#2631, and the
# argument extends verbatim: both are written far upstream (`_run_claude_pilot` →
# `_post_flight_recovery`, in `_rescue_dirty_worktree` and in Phase A), and the
# subshell of term 0 can write nothing at all.
#
# Args: $1 — worktree dir
# Outputs: exactly one of the four values above, no trailing newline.
_rescue_compound_traversal() {
    local wt_dir="${1-}" f

    # `STATUS` is the global `_run_claude_pilot` sets from the pilot's JSON
    # (`.status`). Read here, at the same place and by the same test
    # `_pilot_had_no_shipping_tail` reads it — a second reading of the same
    # field would be a second vocabulary for one fact.
    #
    # mika#2631: a CONJUNCTION, and the second term is what closes the hole.
    # Concluding is not delivering — a pilot that handed its turn back before
    # committing concludes in `success` while dispatch-lib, thirty lines of its
    # own code earlier, has just written that the pipeline was truncated. This
    # REMOVES an early exit rather than adding one: once the exemption is
    # refused, the flow falls into the two measurements below and the value is
    # MEASURED, exactly as for a session that was cut short.
    if [ "${STATUS:-}" = "success" ] && ! _rescue_committed_in_the_pilots_place; then
        printf 'not-applicable'
        return 0
    fi

    # Same guard, same reason, as `_rescue_diff_carries_work`: `git -C ""`
    # silently operates on the dispatch process CWD — a live checkout — so an
    # empty dir would classify the WRONG tree. Here it must fail closed.
    if [ -z "$wt_dir" ] || ! git -C "$wt_dir" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        printf 'absent'
        return 0
    fi
    # No fetched `origin/main` ⇒ both forms below are unmeasurable. `absent`,
    # never a pass: an unreadable signal is never a satisfied term.
    if ! git -C "$wt_dir" rev-parse --verify --quiet origin/main >/dev/null 2>&1; then
        printf 'absent'
        return 0
    fi

    # ── (a) intrinsic: the learning is in the diff ──────────────────────────
    # `core.quotePath=false` + `-z` + process substitution for the reason
    # `_rescue_touches_tracked_tree` states at length: quoted octal escapes on
    # French paths, and bash dropping NULs inside `$(…)`. A `case` glob rather
    # than a regex because bash's `*` spans `/`, so one pattern covers the
    # nested layout this repo actually uses (`docs/solutions/<category>/x.md`).
    while IFS= read -r -d '' f; do
        case "$f" in
            docs/solutions/*.md)
                printf 'attested-solution'
                return 0
                ;;
        esac
    done < <(git -C "$wt_dir" -c core.quotePath=false diff --name-only -z origin/main...HEAD 2>/dev/null)

    # ── (b) declarative: the absence of a learning is stated ────────────────
    # `origin/main..HEAD` (two dots) — the commits this branch adds, which is
    # where a trailer can live; the diff above uses three, which is the content
    # it publishes. The two ranges answer two different questions.
    local _bodies
    _bodies=$(git -C "$wt_dir" log --format='%B' origin/main..HEAD 2>/dev/null) || {
        printf 'absent'
        return 0
    }
    # Here-string, never `printf … | grep -q` (mika#2055): under this library's
    # `pipefail`, `grep -q`'s early exit makes the producer take SIGPIPE and the
    # pipeline read 141 — which here would turn an attested trailer into
    # `absent`, i.e. refuse a PR that had done the work.
    if grep -qE '^Compound: none[[:space:]]+.+$' <<<"$_bodies"; then
        printf 'attested-trailer'
        return 0
    fi

    printf 'absent'
}

# _rescue_require_compound_traversal — may an `absent` verdict refuse? (mika#2563)
#
# DEFAULT DISARMED, and the reason is a measurement that cannot be taken from a
# dispatch worktree: how many rescues carry `STATUS != success` is readable only
# from claude-pilot's logs or the agent database, neither of which the sandbox
# mounts. Known upper bound: ~1.1 rescue/day (16 `wip(` commits over 14 days).
# Arming without that number would put up to one DECISION-CORE PR a day behind a
# HUMAN gesture — the `wip_rescue` daemon parks a DECISION-CORE draft on marker
# `no` (mika#2286). Precedent: mika#2496 shipped `PILOT_MAX_TURNS` disarmed
# pending its V2 distribution; mika#2201 shipped its S2 gate `continue-on-error`.
# This is NOT the mika#2272 case, where the zero was the absence of measurement:
# here the measurement exists, it is simply taken on the marker after deploy.
# The arming probe and its three halts are in the ticket's plan, § Fire-Disposition.
#
# DISTINCT from `MIKA_RESCUE_VERIFY_ENABLED` on purpose: that switch disarms the
# WHOLE mika#2354 measurement and restores the pre-mika#2354 body byte for byte.
# Reusing it to gate one term would be a rollback far wider than what mika#2563
# adds, and an operator reaching for a switch mid-incident is not in a position
# to discover that.
#
# House three-tier parse: absent/empty → disarmed; `1`/`true`/`on`/`yes` →
# armed; `0`/`false`/`no`/`off` → the explicit disarm, silently; anything else →
# disarmed WITH a WARN naming the value between quotes. An unrecognised value
# must not arm by accident on a term that can withhold a PR's green light, and
# it must not disarm in silence either — that is how a setting reads as applied
# while it is not (mika#2293).
#
# Reaches this process by explicit injection from
# `skills/executor.rs::inject_rescue_verify_env` — `sandboxed_pilot_env`
# rebuilds the child env from a positive allowlist, so nothing crosses by
# inheritance. A setting only its reader honours is decorative (mika#2165).
_rescue_require_compound_traversal() {
    local raw="${MIKA_RESCUE_REQUIRE_COMPOUND_TRAVERSAL:-}"
    [ -z "$raw" ] && return 1
    case "${raw,,}" in
        1|true|yes|on) return 0 ;;
        0|false|no|off) return 1 ;;
        *)
            echo "WARN: rescue_compound_traversal_disposition_invalid: MIKA_RESCUE_REQUIRE_COMPOUND_TRAVERSAL='${raw}' is not recognised — staying disarmed (mika#2563)" >&2
            return 1
            ;;
    esac
}

# ─────────────────────────────────────────────────────────────────────────────
# _measure_pipeline_verified — give `rescue-pipeline-verified` a producer.
#
# mika#2354. Two gates read `<!-- rescue-pipeline-verified: yes -->` — qa-review
# Step 1.5 (marker `no` + draft ⇒ `hold[review]`, review over before Step 2) and
# `wip_rescue` (since mika#2286 a DECISION-CORE draft is un-drafted only on the
# literal `yes`, otherwise parked). And `grep -rn "rescue-pipeline-verified: yes"`
# over `skills/`, `scripts/` and `crates/mika-agent/src/` returns ONLY readers:
# no site in this repo has ever written `yes`. The single path to that value was
# a human hand editing the PR body — so the drain could not be autonomous, not
# because it broke, but because the marker that unblocks it had no producer.
#
# `_compose_rescue_pr_body` wrote the literal `no` unconditionally, thirty lines
# below, while its sibling `rescue-diff` marker is a MEASURED fact
# (`_rescue_diff_carries_work`). The producer/consumer split existed for one of
# the two markers; this is the other one's missing half.
#
# WHAT `yes` MEANS, and it is deliberately narrow: "the local pipeline is
# complete, the review may begin". NOT "this work is good" — that is the review
# that follows. mika#2286 fixed the sense of the marker as a FRESH verification,
# and its lesson is why the terms below are EXECUTIONS rather than an inspection
# of shape: a `yes` posed on the mere presence of artefacts would reopen that
# ticket under another name.
#
# Conjunction, cheapest term first, short-circuited on the first failure:
#   0. compound-traversal — a session the SDK killed does not attest a complete
#                         pipeline (mika#2563). Placed first because it reads
#                         one variable and two git plumbing calls, so it
#                         short-circuits ahead of the two cargo invocations.
#                         Gated in DISPOSITION by
#                         `_rescue_require_compound_traversal` (default
#                         disarmed); its classification runs regardless.
#   1. diff             — the captured diff carries work (reuses the mika#2157
#                         predicate; an incident-only diff can satisfy no AC and
#                         has nothing to verify)
#   2. worktree-dirty   — nothing left outside the commit the PR will publish,
#                         under the rescue's own scaffold exclusions
#   3. fmt              — `cargo fmt --all --check`
#   4. clippy           — `cargo clippy --workspace --all-targets -- -D warnings`
#   5. verify-pipeline  — `scripts/verify-pipeline.sh origin/main`
#
# `-D warnings` on term 4 follows BOTH house precedents rather than diverging
# from them: `ci.yml` runs `cargo clippy --all-targets --all-features -- -D
# warnings`, and `wip_rescue`'s own clippy gate (`wip_rescue.rs`) runs
# `cargo clippy --manifest-path … --tests -- -D warnings`. It is also the one
# invocation whose exit code expresses the plan's stated criterion ("rc=0, zero
# `warning:` line") without parsing output.
#
# `origin/main` on term 5 is LOAD-BEARING, not decoration: `verify-pipeline.sh`
# defaults to `BASE_REF="${1:-main}"`, and a dispatch worktree's local `main` can
# be days stale — the docs/source bucket split would then be computed on a diff
# that is not the one the PR publishes. `origin/main` is the mode CI uses and the
# script's own usage block documents.
#
# Term 5 is STRICTER here than in CI, knowingly (mika#2354 § Fire-Disposition
# D1-bis): two of the script's three exemption mechanisms read artefacts that do
# not exist yet at measurement time — the `documentation` label is inherited
# through `Closes #N` in the PR BODY (`gh pr create` has not run), and the
# `pipeline-exempt` label is read from `GITHUB_EVENT_PATH` (absent off-runner).
# Only the `Pipeline-Exempt:` commit trailer works. A legitimately docs-only
# ticket therefore reads `no` here while it would pass in CI. That `no` is
# accepted rather than compensated: it sits on the safe side of the asymmetry
# below, and the body names the term so the operator reads the cause instead of
# investigating it. The remedy, if the measured frequency justifies one, is a
# fourth exemption mechanism readable BEFORE the PR exists — a separate ticket,
# never a term 5 made permissive here.
#
# FAIL-CLOSED WITHOUT EXCEPTION. Anything that is not an explicit success yields
# `no`: missing command, exhausted budget, empty `$WORKTREE_DIR`, unreadable
# repo, absent or non-executable `verify-pipeline.sh`. We can therefore never be
# more permissive than today, where the value is `no` in every circumstance. The
# asymmetry is the one mika#2157 already arbitrated on this very PR body: one
# `no` too many costs a visible, reversible operator gesture; one `yes` too many
# opens the review on incomplete work, and the two remaining protections
# (`--draft`, the marker) are "revocable by a single human gesture".
#
# Args: $1 — worktree dir
# Returns: 0 when every term holds, and prints NOTHING.
#          1 otherwise, printing the failing term's wire name on the FIRST line
#          and an excerpt of its output on the following ones. The caller splits
#          on that first newline.
_measure_pipeline_verified() {
    local wt_dir="$1"
    local budget deadline remaining out rc

    # Same guard, same reason, as `_rescue_diff_carries_work`: `git -C ""`
    # silently operates on the dispatch process CWD — a live checkout — so an
    # empty dir would measure the WRONG tree, and a tree that happens to be
    # clean would land fail-OPEN, the one direction forbidden here.
    if [ -z "$wt_dir" ] || ! git -C "$wt_dir" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        printf 'worktree-unusable\nnot a readable git worktree: %s\n' "${wt_dir:-<empty>}"
        return 1
    fi

    budget=$(_rescue_verify_budget_secs)
    deadline=$(( $(date +%s) + budget ))

    # ── Term 0: the compound decision was traversed (mika#2563) ─────────────
    # Before the budget clock matters and before anything shells out: the two
    # git plumbing calls behind this cost microseconds, and a truncated session
    # has no business spending a 900s budget on cargo to be told `no` at the
    # end. The refusal is on the TRUNCATION, never on the absence of a file —
    # see `_rescue_compound_traversal`'s header for the 71 % that makes the
    # latter unshippable.
    local _traversal
    _traversal=$(_rescue_compound_traversal "$wt_dir")
    if [ "$_traversal" = "absent" ] && _rescue_require_compound_traversal; then
        # mika#2631: the sentence must stay TRUE of both populations this term now
        # has. It used to open on "the pilot session did not conclude", which was
        # exact while `STATUS != success` was the only way in; on a rescue that
        # committed in the pilot's place the status IS `success`, so that opening
        # would read "did not conclude (status: success)" — a sentence refuting
        # itself. The same exchange this ticket refuses to make at
        # `_pilot_had_no_shipping_tail`: a false marker traded for a false
        # sentence. So the refusal states what is MISSING (the attestation) and
        # names the two facts behind it, each of which is independently readable.
        local _why_measured=""
        _rescue_committed_in_the_pilots_place \
            && _why_measured=", and dispatch-lib committed in the pilot's place"
        printf 'compound-traversal\nnothing attests the compound decision was traversed (pilot status: %s%s).\nNo docs/solutions/**/*.md in `origin/main...HEAD`, and no `Compound: none — <reason>` trailer in `origin/main..HEAD`.\nLift it either way: write the learning, or state in a commit trailer that there is none.\n' \
            "${STATUS:-<unreadable>}" "$_why_measured"
        return 1
    fi

    # ── Term 1: the diff carries work ───────────────────────────────────────
    if ! _rescue_diff_carries_work "$wt_dir"; then
        printf 'diff\nthe captured diff carries no work (incident-only, empty, or unmeasurable)\n'
        return 1
    fi

    # ── Term 2: nothing left outside the commit the PR will publish ─────────
    # Same scaffold exclusions as the rescue commit's own `git add -A`: a path
    # the rescue refuses to stage is not pilot content and must not make the
    # worktree read dirty. One list, on RESCUE_EXCLUDE_PATHSPEC (mika#2348 D2).
    # `-c core.quotePath=false` for the reason `_rescue_diff_carries_work`
    # states — this repo's paths are written in French.
    out=$(git -C "$wt_dir" -c core.quotePath=false status --porcelain -- \
        "${RESCUE_EXCLUDE_PATHSPEC[@]}" 2>&1) || {
        printf 'worktree-dirty\ncould not read worktree status\n%s\n' "$(_rescue_verify_excerpt "$out")"
        return 1
    }
    if [ -n "$out" ]; then
        printf 'worktree-dirty\n%s\n' "$(_rescue_verify_excerpt "$out")"
        return 1
    fi

    # ── Term 3: formatting ──────────────────────────────────────────────────
    remaining=$(( deadline - $(date +%s) ))
    if [ "$remaining" -le 0 ]; then
        printf 'budget\nthe %ss measurement budget was exhausted before `cargo fmt`\n' "$budget"
        return 1
    fi
    # `if out=$(…); then rc=0; else rc=$?; fi` rather than `out=$(…); rc=$?`:
    # the handlers source this file under `set -e`, where a failing command
    # substitution in a plain assignment terminates the dispatch outright.
    if out=$(_rescue_verify_run "$remaining" "$wt_dir" cargo fmt --all --check 2>&1); then rc=0; else rc=$?; fi
    if [ "$rc" -ne 0 ]; then
        [ "$rc" -eq 124 ] && { printf 'budget\n`cargo fmt --all --check` exceeded the remaining measurement budget\n'; return 1; }
        printf 'fmt\n%s\n' "$(_rescue_verify_excerpt "$out")"
        return 1
    fi

    # ── Term 4: lint ────────────────────────────────────────────────────────
    remaining=$(( deadline - $(date +%s) ))
    if [ "$remaining" -le 0 ]; then
        printf 'budget\nthe %ss measurement budget was exhausted before `cargo clippy`\n' "$budget"
        return 1
    fi
    if out=$(_rescue_verify_run "$remaining" "$wt_dir" cargo clippy --workspace --all-targets -- -D warnings 2>&1); then rc=0; else rc=$?; fi
    if [ "$rc" -ne 0 ]; then
        [ "$rc" -eq 124 ] && { printf 'budget\n`cargo clippy` exceeded the remaining measurement budget\n'; return 1; }
        printf 'clippy\n%s\n' "$(_rescue_verify_excerpt "$out")"
        return 1
    fi

    # ── Term 5: the /mika pipeline's own artefact check ─────────────────────
    if [ ! -x "$wt_dir/scripts/verify-pipeline.sh" ]; then
        printf 'verify-pipeline\nscripts/verify-pipeline.sh is absent or not executable in the worktree\n'
        return 1
    fi
    remaining=$(( deadline - $(date +%s) ))
    if [ "$remaining" -le 0 ]; then
        printf 'budget\nthe %ss measurement budget was exhausted before `verify-pipeline.sh`\n' "$budget"
        return 1
    fi
    if out=$(_rescue_verify_run "$remaining" "$wt_dir" ./scripts/verify-pipeline.sh origin/main 2>&1); then rc=0; else rc=$?; fi
    if [ "$rc" -ne 0 ]; then
        [ "$rc" -eq 124 ] && { printf 'budget\n`verify-pipeline.sh` exceeded the remaining measurement budget\n'; return 1; }
        printf 'verify-pipeline\n%s\n' "$(_rescue_verify_excerpt "$out")"
        return 1
    fi

    return 0
}

# _rescue_verify_enabled — is the mika#2354 measurement armed?
#
# Default armed. `0` / `false` / `no` / `off` (case-insensitive) disarm it, which
# restores the pre-mika#2354 body VERBATIM (`_compose_rescue_pr_body` called with
# its pre-fix argument shape), with no redeploy. The rollback has to be exact:
# one that also changed the shape of the body would not be a rollback, and an
# operator reaching for the switch mid-incident is not in a position to discover
# that.
#
# The variable reaches this process by explicit injection from
# `skills/executor.rs::inject_rescue_verify_env` — `sandboxed_pilot_env` rebuilds
# the child env from a positive allowlist, so nothing crosses by inheritance. A
# setting only its reader honours is a decorative setting (mika#2165).
_rescue_verify_enabled() {
    local raw="${MIKA_RESCUE_VERIFY_ENABLED:-1}"
    case "${raw,,}" in
        0|false|no|off) return 1 ;;
        *) return 0 ;;
    esac
}

# _rescue_verify_budget_secs — the measurement's global budget, in seconds.
#
# House three-tier convention: absent/empty → default; unreadable, `0` or
# negative → default + WARN. `0` does NOT disarm — that is
# `MIKA_RESCUE_VERIFY_ENABLED`'s job, and reading a typo'd budget as a disarm
# would silently restore the producerless marker this ticket exists to remove.
#
# Default 900s, aligned on `wip_rescue`'s clippy gate, which already runs this
# class of work one step downstream.
_rescue_verify_budget_secs() {
    local raw="${MIKA_RESCUE_VERIFY_BUDGET_SECS:-}"
    if [ -z "$raw" ]; then
        echo 900
        return
    fi
    if ! [[ "$raw" =~ ^-?[0-9]+$ ]] || [ "$raw" -le 0 ]; then
        echo "WARN: rescue_verify_budget_invalid: MIKA_RESCUE_VERIFY_BUDGET_SECS='${raw}' is not a positive integer — falling back to 900s" >&2
        echo 900
        return
    fi
    echo "$raw"
}

# _rescue_verify_run — run one measurement term inside the remaining budget.
#
# `timeout` yields 124 on expiry, which the caller reads as `budget` rather than
# as the term's own failure — the two are different facts and the operator acts
# on them differently. When `timeout` is unavailable the command runs unbounded
# and the caller's next deadline check catches the overrun: the budget still
# holds, one term late. Degrading to "cannot measure" there would be fail-closed
# in the letter and useless in practice on a host missing coreutils.
#
# Args: $1 — seconds remaining, $2 — worktree dir, $3.. — command + args.
_rescue_verify_run() {
    local secs="$1" wt_dir="$2"; shift 2
    if command -v timeout >/dev/null 2>&1; then
        ( cd "$wt_dir" && timeout "$secs" "$@" )
    else
        ( cd "$wt_dir" && "$@" )
    fi
}

# _rescue_verify_excerpt — the part of a failing term's output an operator acts on.
#
# Diagnostic lines first (`error:`, `warning:`, `FAIL:`, rustfmt's `Diff in`, a
# panic), because a cargo invocation's FIRST lines are `Compiling …` and would
# say nothing. Falls back to the head of the output when nothing matches — which
# is the shape `verify-pipeline.sh` already has, its own first line being
# `FAIL: …`. Capped so a red clippy cannot bloat the PR body.
# Written with here-strings and one `awk` rather than `grep | head` pipelines:
# `head` closes the pipe at its limit, the producer takes SIGPIPE, and under the
# `pipefail` this library is sourced into that 141 becomes the pipeline's status
# (mika#2055). No pipeline, no SIGPIPE.
_rescue_verify_excerpt() {
    local out="$1" picked
    picked=$(grep -E '^(error|warning|FAIL|Diff in|thread |note: )' <<<"$out" || true)
    [ -z "$picked" ] && picked=$(grep -v '^[[:space:]]*$' <<<"$out" || true)
    awk 'NR<=12 { print substr($0, 1, 500) }' <<<"$picked"
}

# _compose_rescue_pr_body — build the body of a recovery PR (mika#2157).
#
# Extracted from the heredoc that used to sit inline in `gh pr create`'s --body
# argument, on the precedent `_derive_recovery_pr_title` already set for the
# title. Under the inline shape the closing-reference decision was only testable
# by stubbing `gh` and re-reading its argv; as a function it is exercised against
# real temporary git repositories, so the probe traverses the actual `git diff`
# instead of a reconstruction of it written from the plan.
#
# Emits `<!-- rescue-diff: carries-work -->` + `Closes #N` when the captured diff
# carries work, and `<!-- rescue-diff: incident-only -->` + `Refs #N` otherwise,
# with the incident-only case announced in the body's FIRST line. qa-review
# Step 1.5 reads that marker rather than re-judging the diff: the producer
# measures once, the consumer reads — the same shape mika#1618 established for
# the `rescue-pipeline-verified` marker, and for the same reason (two independent
# judgements of one fact diverge).
#
# mika#2354 gave the OTHER marker its producer: `rescue-pipeline-verified` is no
# longer the hard-coded literal `no` but the measured verdict of
# `_measure_pipeline_verified`, passed in by the caller. Passed in rather than
# measured here, deliberately: this function is called by tests against
# throwaway repositories, and running two cargo invocations to compose a string
# would make the composer's own tests depend on the health of a temp crate.
#
# Args: $1 — worktree dir
#       $2 — recovery class ("dirty-worktree" or "commit-pushed-no-pr")
#       $3 — class fact sentence
#       $4 — issue number
#       $5 — pipeline-verified verdict, `yes` or `no` (mika#2354; anything that
#            is not the literal `yes` reads as `no` — fail-closed, and an absent
#            argument keeps the pre-mika#2354 call shape working)
#       $6 — failing term's wire name, empty when none (kill-switch, or `yes`)
#       $7 — excerpt of the failing term's output, empty when none
#       $8 — compound-traversal verdict (mika#2563), empty when not measured
# Reads SESSION_ID / TURNS / COST from the environment, as the heredoc did.
# Outputs: the PR body to stdout.
#
# AC4 invariant: with $5..$8 absent or ("no", "", "", "") the body is
# BYTE-IDENTICAL to the pre-mika#2354 one. That is what makes
# `MIKA_RESCUE_VERIFY_ENABLED=0` a real rollback — one that also changed the
# shape of the body would not be one. mika#2563 extends the invariant to its own
# argument rather than weakening it: the kill-switch path passes $8 empty, so
# the marker is absent exactly where the pre-fix body had nothing.
#
# mika#2563: $8 is written WHATEVER ITS VALUE and whatever the disposition of
# `_rescue_require_compound_traversal` — including `absent` on a disarmed
# deployment, where it does NOT flip `$5`. That is the whole difference between
# a disarmed detector and a mute one (mika#2205), and it is what makes the
# arming condition measurable on the artefact instead of intuited: the body is
# the only durable surface here, `_post_flight_recovery`'s stderr being the
# `Stdio::piped()` handle the executor reads only under `if !status.success()`
# (Signal M, the mika#2050 class).
_compose_rescue_pr_body() {
    local wt_dir="$1" recovery_class="$2" class_fact="$3" issue_num="$4"
    local verified="${5:-no}" failed_term="${6:-}" failed_excerpt="${7:-}"
    local compound_traversal="${8:-}"
    local diff_marker issue_ref lede=""
    local verify_marker="" operator_line verify_detail="" compound_marker=""

    [ "$verified" = "yes" ] || verified="no"

    [ -n "$compound_traversal" ] && compound_marker="
<!-- compound-traversal: ${compound_traversal} -->"

    if [ "$verified" = "yes" ]; then
        # No object left for the operator gesture: naming it anyway would keep
        # the door shut in the reader's mind after the code opened it.
        operator_line="**Auto-rescued PR.** dispatch-lib measured the local pipeline as complete before opening this PR (mika#2354): the diff carries work, the worktree is clean, \`cargo fmt --all --check\` and \`cargo clippy --workspace --all-targets\` are green, and \`scripts/verify-pipeline.sh origin/main\` passes. That attests the pipeline is complete and the review may begin — not that the work is good, which is what the review decides."
    elif [ -n "$failed_term" ]; then
        # The `no` becomes actionable: it says which term to treat. Before
        # mika#2354 it said only that something, somewhere, was unverified.
        verify_marker="
<!-- rescue-verify-failed: ${failed_term} -->"
        operator_line="**Auto-rescued PR.** dispatch-lib measured the local pipeline as INCOMPLETE before opening this PR (mika#2354): the \`${failed_term}\` term failed. Operator: treat that term, then either un-draft this PR or set the marker above to \`yes\`."
        if [ -n "$failed_excerpt" ]; then
            verify_detail="
<details><summary>rescue-verify-failed: ${failed_term}</summary>

\`\`\`
${failed_excerpt}
\`\`\`

</details>
"
        fi
    else
        # Kill-switch (or a pre-mika#2354 caller): verbatim pre-fix sentence.
        operator_line="**Auto-rescued PR.** Operator: verify pipeline completion, then either un-draft this PR or set the marker above to \`yes\`."
    fi

    if _rescue_diff_carries_work "$wt_dir"; then
        diff_marker="carries-work"
        issue_ref="Closes #${issue_num}"
    else
        diff_marker="incident-only"
        issue_ref="Refs #${issue_num}"
        lede="> **This recovery carries no fix.** Every file in the captured diff is a
> grooming/dispatch artefact, so this PR cannot satisfy any acceptance criterion
> of #${issue_num}. It exists so the captured state is not lost — not to be merged.
> The issue reference at the bottom is deliberately non-closing.

"
    fi

    cat <<RESCUEBODY
${lede}## Auto-rescued PR (dispatch-lib recovery, class: ${recovery_class})

<!-- rescue-pipeline-verified: ${verified} -->
<!-- rescue-diff: ${diff_marker} -->${verify_marker}${compound_marker}

This PR was created by dispatch-lib's git-workflow recovery. ${class_fact}

${operator_line}
${verify_detail}
### Recovery metadata
- Recovery class: \`${recovery_class}\`
- Pilot session: \`${SESSION_ID:-unknown}\`
- Turns: ${TURNS:-unknown}
- Cost: \$${COST:-unknown}

${issue_ref}
RESCUEBODY
}

# Le refus de lecture du callout, annexé au `RESULT` (mika#2194).
#
# `_PLAN_CALLOUT_REFUSAL` est posée par `_detect_plan_on_branch` quand
# `mika plan-callout` a rendu ≥2 — « je n'ai pas pu regarder ». Le dispatch
# continue sur `/mika`, donc il RÉUSSIT, donc son stderr d'avant-pilote est
# perdu (classe mika#2050). Sans cette annexe, le seul refus que ce ticket
# ajoute serait invisible exactement dans le cas où il tire.
#
# Préfixé `REFUSED (plan-callout, mika#2194)` comme les refus de `cwd-guard.sh`
# (mika#2536) et de `pr-push-guard.sh` (mika#2520), pour que la requête
# opérateur soit la même famille :
#   SELECT id, result FROM tasks WHERE result LIKE 'REFUSED (plan-callout%';
#
# Idempotent (`grep -qF`, le motif de `_gate_non_empty_cycle`) : le trap EXIT et
# `_deliver_callback` peuvent tourner dans le même process, et une ligne écrite
# deux fois se lirait comme deux refus.
_annex_plan_callout_refusal() {
    [ -n "${_PLAN_CALLOUT_REFUSAL:-}" ] || return 0
    if grep -qF -- 'REFUSED (plan-callout, mika#2194)' <<<"${RESULT:-}"; then
        return 0
    fi
    RESULT="${RESULT:-}

REFUSED (plan-callout, mika#2194) ${_PLAN_CALLOUT_REFUSAL}"
}

# _annex_arch_disposition_refusal — le jumeau du précédent pour la bascule des
# deux lecteurs de disposition (mika#2194, vol 5). Même raison, même forme, une
# seule différence : le motif arrive par FICHIER et non par variable, parce que
# l'enveloppe qui l'écrit *est* un sous-shell (les trois appelants capturent en
# `$(...)`), donc une globale qu'elle poserait mourrait avec elle.
#
# C'est ce qui rend l'AC3 tenable sans toucher aux appelants : un code `≥2` ne
# remonte pas par le code de retour — il ne le pourrait pas, un avortement sous
# errexit partirait dans le trap `EXIT`, qui délivre son propre callback et
# n'appelle aucune annexe, et produirait « HANDLER CRASH » sans le motif. Le
# refus voyage donc par le fichier et se lit ici, au point unique par lequel
# tout `RESULT` sort.
_annex_arch_disposition_refusal() {
    local motif
    [ -f "${_ARCH_DISPOSITION_REFUSAL_FILE:-}" ] || return 0
    motif=$(cat "$_ARCH_DISPOSITION_REFUSAL_FILE" 2>/dev/null) || return 0
    [ -n "$motif" ] || return 0
    if grep -qF -- 'REFUSED (arch-disposition, mika#2194)' <<<"${RESULT:-}"; then
        return 0
    fi
    RESULT="${RESULT:-}

REFUSED (arch-disposition, mika#2194) ${motif}"
}

_deliver_callback() {
    # mika#1996: every delivery path crosses the non-empty-output gate. First
    # executable statement, so no future early-return above it can skip it.
    # Delivery outranks measurement: a gate that failed must never be the reason
    # a callback does not arrive. Its own failure is announced rather than
    # swallowed — a silent gate is the defect this ticket exists to remove.
    _gate_non_empty_cycle || echo "cycle_output.gate_error: the non-empty-output gate failed (rc=$?) — delivering the callback unchanged" >&2
    # mika#2194: same reasoning one notch further — a refusal announced only on
    # a stderr nobody reads is the Signal M defect. Annexed here, at the single
    # point every RESULT leaves by, and after the gate so a refusal can never be
    # what makes a callback fail to arrive.
    _annex_plan_callout_refusal
    _annex_arch_disposition_refusal
    # mika#2155: end the loop's live claim BEFORE the message that can start
    # the next dispatch on this ticket. No-op unless _set_up_worktree claimed
    # (ISSUE_SEAT_CLAIMED=1); the EXIT trap repeats it only if this one failed.
    _release_issue_seat "$REPO" "$ISSUE_NUM" || true
    set +e
    if [ -n "$AGENT" ]; then
        mika ask --task-id "$TASK_ID" --task-complete --agent "$AGENT" -- "$RESULT"
    else
        mika ask --task-id "$TASK_ID" --task-complete -- "$RESULT"
    fi
    CALLBACK_EXIT=$?
    CALLBACK_SENT=1
    # Success path: clean up trace file (mika#887)
    rm -f "$TRACE_FILE"
    set -e

    if [ "$CALLBACK_EXIT" -ne 0 ]; then
        echo "ERROR: callback delivery failed (exit $CALLBACK_EXIT) for task $TASK_ID" >&2
    fi
}

# Le chemin de plan porté par le callout d'un corps d'issue, normalisé — ou rien.
#
# mika#2120 : le second lecteur aveugle. Le callout existe en deux écritures, nue
# (`docs/plans/…`) et préfixée par le dépôt (`mika/docs/plans/…`), et la seconde
# est celle que la spec de grooming prescrivait. Le motif d'origine exigeait
# `docs/plans/` collé au backtick : sur un corps préfixé il rendait une chaîne
# vide, `_detect_plan_on_branch` retournait 0 sans un mot, et le pilote partait
# sur `/mika` au lieu de `/ce-work <plan>`. Corriger `is_groomed` seul aurait
# déplacé la mort ici — la promotion aurait réussi, le dispatch serait mort plus
# loin.
#
# Le segment optionnel est **identique** à celui du prédicat Rust
# (`auto_pull::extract_plan_path`) : un seul segment, premier caractère non
# ponctuel, donc `../docs/plans/` et `a/b/docs/plans/` sont refusés comme
# `docs/brainstorms/` l'est.
#
# **La normalisation est ce qui rend la tolérance utile.** Le chemin est résolu en
# `"$WORKTREE_DIR/$PLAN_PATH"` et `$WORKTREE_DIR` est déjà la racine du
# sous-dépôt : `mika/docs/plans/x.md` y désigne `…/mika/mika/docs/…`, qui
# n'existe pas. Accepter le préfixe sans retirer le segment ne ferait que déplacer
# l'échec d'un `grep` vide à un `-f` faux. C'est exactement ce que fait déjà la
# porte de dispatch (`_committed_plan_on_branch`) en essayant les deux formes.
#
# L'ancrage `^` est ajouté au passage, comme côté Rust : il distingue le callout
# de la prose qui en parle. Il ne distingue pas le callout de sa citation dans un
# bloc de code — cette moitié-là n'existe que côté Rust, où elle garde une
# promotion ; ici un faux positif est déjà rattrapé par le test `-f` qui suit.
#
# Ce rattrapage est PARTIEL, et mika#2609 l'a tranché plutôt que corrigé : le
# `-f` couvre un chemin inexistant, pas un chemin existant cité dans un bloc.
# Mesure du 2026-10-01 sur 1 261 tickets — 639 callouts `Plan`, 9 cités dans un
# bloc, 2 pointant un plan existant, **0 sur un ticket ouvert**, et cette
# fonction ne lit le corps que d'un ticket qu'on dispatche, donc ouvert. La
# population est vide ; aligner la politique de fences sur le Rust achèterait une
# garde sur rien, et l'échangerait contre un faux NÉGATIF — un callout qui
# n'existe que dans un bloc serait ignoré, `_detect_plan_on_branch` partirait sur
# `/mika` au lieu de `/ce-work <plan>`, c'est-à-dire la mort du dispatch décrite
# juste au-dessus. Condition de réveil : `docs/dormeurs.md`, entrée mika#2609.
#
# ─────────────────────────────────────────────────────────────────────────────
# mika#2194 — CE LECTEUR DÉLÈGUE. IL NE PORTE PLUS DE MOTIF.
#
# Le motif vit dans `crates/mika-agent/src/plan_callout.rs`, seul et unique, et
# cette fonction l'interroge par `mika plan-callout`. Les trois classes de panne
# que mika#2194 cite — portée des guillemets (cpp#157), `>` littéral pris pour
# redirection, jetons matchés en sous-chaîne (#2188) — sont des pièges de
# parsing DANS le code du prédicat, et un `Regex` Rust sur un `&str` n'en a
# aucun : ni portée de guillemets, ni redirection, ni sous-chaîne accidentelle,
# et le compilateur refuse une regex invalide.
#
# Effet de bord non anticipé par le ticket, et réel : le `grep -oP` retiré était
# une dépendance à PCRE (`\K`), que `grep -P` ne garantit pas (busybox, macOS).
# La délégation la retire du chemin critique du dispatch.
#
# Le corps passe par un FICHIER, jamais par un argument : il porte des retours à
# la ligne, des backticks et des `$`, donc le passer en argv ré-introduirait la
# classe de panne de portée de guillemets dans le geste même qui prétend la
# fermer. La sous-commande n'a pas de variante positionnelle.
#
# PAS DE REPLI BASH, et c'est une décision : un repli serait une seconde
# implémentation, c'est-à-dire précisément ce qu'on retire. La dépendance à
# `mika` n'est pas nouvelle — `dispatch_claude_pilot` refuse déjà de démarrer
# sans lui (« Error: mika CLI is required »).
#
# Les trois codes de sortie sont RELAYÉS TELS QUELS, et c'est le contrat que
# `_detect_plan_on_branch` lit : 0 = un callout a été lu · 1 = aucun callout
# (la réponse est « non ») · ≥2 = je n'ai pas pu regarder. Avant la bascule
# cette fonction rendait `1` dans les deux derniers cas et l'appelant faisait
# `|| return 0`, donc une erreur de lecture se lisait comme « pas de plan ».
#
# ─────────────────────────────────────────────────────────────────────────────
# QUATRE APPELANTS DEPUIS mika#3174, ET LE FAN-IN N'ENFREINT PAS C2
#
#   1. `_detect_plan_on_branch` — « quel fichier ouvrir ? » (phase 1) : résout
#      `"$WORKTREE_DIR/$PLAN_PATH"` et bascule `ENTRY_COMMAND` sur `/ce-work`.
#      Traite `≥2` par un refus nommé qui laisse le pilote partir sur `/mika`.
#   2. `_committed_plan_on_branch` — « quel chemin ce corps nomme-t-il ? »
#      (phase 2) : le résout contre l'arbre de la branche, le lie au ticket
#      (mika#2034) et REFUSE le grooming s'il tient. Traite `≥2` en fail-open.
#   3. le `elif` de `_set_up_worktree` — « ce corps porte-t-il un callout ? »
#      (phase 2) : une ligne de journal, `dispatch_gate_groom_allowed_stale_callout`.
#      La distinction 0/1 EST sa réponse booléenne ; il jette le chemin.
#   4. le court-circuit d'idempotence de `_write_canonical_callout` — « le
#      callout déjà présent nomme-t-il le plan que CE groom vient de valider ? »
#      (mika#3174) : compare le chemin rendu à `plan_relpath` et n'escamote
#      l'écriture que sur égalité. Traite `1` ET `≥2` par l'ÉCRITURE — écrire
#      est idempotent (le chemin REPLACE repose un bloc unique), un
#      court-circuit de trop est le défaut mesuré.
#
# C2 du § 3 de `docs/architecture/dispatch-lib-migration.md` (« un seul
# appelant ») est un critère de SÉLECTION d'un maillon à migrer, pas une
# contrainte sur le fan-in d'un site de délégation déjà migré. Le coût de la
# preuve de parité croît avec le nombre de MAILLONS, jamais avec le nombre
# d'appelants d'un lecteur unique — c'est le contraire qui est vrai, chaque
# appelant de plus étant une copie de moins. Sans cette note, un futur lecteur
# croirait C2 enfreint et re-dupliquerait le motif pour le « respecter ».
#
# COÛT, CHIFFRÉ. Un dispatch dev-groom paie au plus QUATRE démarrages de `mika` :
# l'appelant 2 depuis `_set_up_worktree`, l'appelant 3 sur la branche `elif`,
# l'appelant 2 depuis la composition du `RESULT` d'un groom non convergé, puis
# l'appelant 4 sur le chemin GROOMED — une seule fois par groom convergent,
# puisque `_write_canonical_callout` n'est appelé que là. Un inventaire qui ne
# compte pas son dernier entrant mentirait avec l'autorité d'un inventaire
# (mika#2608), d'où la révision du plafond de TROIS à QUATRE.
# Contre un dispatch qui dure des minutes à des heures, c'est l'arithmétique du
# § 2 du document de migration. La sonde S3 (le coût réel d'un démarrage, NON
# mesuré depuis le bac à sable) reste la précondition : si un démarrage dépasse
# ce que quatre tolèrent, c'est le PLACEMENT dans `main.rs` qu'il faut réparer,
# jamais un cache — un cache sur un prédicat pur est une seconde source de
# vérité, c'est-à-dire la duplication qu'on vient de retirer. Le coût croît avec
# les MAILLONS vers le lecteur unique, jamais avec le nombre d'appelants d'un
# seul lecteur.
_extract_plan_path() {
    local body="$1" tmp path rc=0

    tmp=$(mktemp "${TMPDIR:-/tmp}/mika-plan-callout.XXXXXX") || {
        echo "dispatch-lib: REFUSED (plan-callout, mika#2194) body_file_unwritable: mktemp a échoué" >&2
        return 2
    }
    printf '%s\n' "$body" > "$tmp" || {
        rm -f "$tmp"
        echo "dispatch-lib: REFUSED (plan-callout, mika#2194) body_file_unwritable: écriture impossible dans $tmp" >&2
        return 2
    }

    path=$(mika plan-callout --body-file "$tmp") || rc=$?
    rm -f "$tmp"

    case "$rc" in
    0) printf '%s\n' "$path" ;;
    1) return 1 ;;
    *)
        # `mika` sort non-zéro sur une sous-commande inconnue, donc un
        # `dispatch-lib` neuf servi par un `mika` ancien atterrit ici : refus
        # bruyant, jamais un PLAN_PATH vide. Ce n'est pas produit par
        # `make deploy` (le binaire qui seede est celui qui est installé) mais
        # une copie à la main le produit, et il faut que ce soit lisible.
        echo "dispatch-lib: REFUSED (plan-callout, mika#2194) subcommand_error: 'mika plan-callout' a rendu $rc" >&2
        return "$rc"
        ;;
    esac
}

_detect_plan_on_branch() {
    # Plan-on-branch detection (mika#1074): When the issue body contains a groomed
    # plan callout, override ENTRY_COMMAND from "/mika" to "/ce:work <path>".
    # This eliminates the narrate-then-exit failure class — the model no longer
    # needs to "decide" to invoke /ce:work because the entry command does it directly.
    #
    # Only applies to dev-pilot skill. dev-groom has its own entry command.
    # Falls back silently (no-op) when any precondition fails.

    # Guard: only override for dev-pilot
    [ "$SKILL" = "dev-pilot" ] || return 0

    # Guard: need an issue body to parse
    [ -n "$ISSUE_BODY" ] || return 0

    # Guard: need a worktree directory for file validation
    [ -n "$WORKTREE_DIR" ] || return 0

    # Extract plan path from the callout pattern, in either écriture:
    #   > - **Plan:** `docs/plans/<filename>.md` (committed on branch @ <sha>)
    #   > - **Plan:** `<repo>/docs/plans/<filename>.md` (committed on branch @ <sha>)
    # The `docs/plans/` literal is what avoids false positives on prose containing
    # "Plan:" (consistent with the self-dev bypass predicate); the optional repo
    # segment is mika#2120. `_extract_plan_path` returns the path already
    # normalized relative to $WORKTREE_DIR.
    #
    # Guard: no callout, or a callout whose path is not a plan → no-op. The
    # helper never succeeds with an empty path, so its exit code IS the
    # emptiness guard; a second `[ -n "$PLAN_PATH" ]` here would be dead.
    #
    # mika#2194 — TROIS codes, pas deux, et c'est le livrable de R2.
    #
    # `1` garde le comportement d'aujourd'hui (aucun callout → no-op, le pilote
    # part sur `/mika`). `≥2` est une population NEUVE, créée par la migration :
    # avant elle, le corps était en variable et il n'y avait pas de fichier à ne
    # pas pouvoir lire. La confondre avec `1` fabriquerait un silence qui
    # n'existait pas — un `PLAN_PATH` vide sur une erreur de lecture, donc un
    # pilote qui part sur `/mika` en croyant que le ticket n'est pas groomé.
    # Le refus est donc nommé, et il est bruyant.
    local PLAN_PATH _plan_rc=0
    PLAN_PATH=$(_extract_plan_path "$ISSUE_BODY") || _plan_rc=$?
    if [ "$_plan_rc" -ge 2 ]; then
        echo "dispatch-lib: REFUSED (plan-callout, mika#2194) — lecture du callout impossible (code $_plan_rc)." >&2
        # Le stderr d'avant-pilote est structurellement PERDU sur un dispatch
        # qui réussit (classe mika#2050 : il hérite du `Stdio::piped()` de
        # l'exécuteur, que celui-ci ne lit que dans sa branche
        # `if !status.success()`) — et ce refus laisse justement le dispatch
        # réussir sur `/mika`. Une surface qui n'est lue nulle part
        # reproduirait le défaut du Signal M, donc le motif voyage jusqu'au
        # `RESULT` du callback, là où l'opérateur le cherchera déjà.
        _PLAN_CALLOUT_REFUSAL="lecture du callout impossible (code $_plan_rc) — ENTRY_COMMAND laissé sur '/mika'"
        return 0
    fi
    [ "$_plan_rc" -eq 0 ] || return 0

    # Validate the plan file exists in the worktree
    if [ -f "$WORKTREE_DIR/$PLAN_PATH" ]; then
        # compound-engineering 3.x renamed `name: ce:work` → `name: ce-work`
        # (CHANGELOG #503). The plugin's `/ce:work` slash command was removed; the
        # canonical invocation is now `/ce-work`. Dispatch-lib must use the new
        # form or claude-pilot exits 7ms with `[error] pipeline_incomplete:` (no
        # API call). See mika#1345.
        ENTRY_COMMAND="/ce-work $PLAN_PATH"
        # mika#2492: `/ce-work` is "implementation and local verification only,
        # without the shipping tail" — this pilot will not open a PR, and that
        # is its perimeter, not a truncation. Stamped HERE, on the line that
        # takes the decision, so the fact travels from its producer instead of
        # being reconstructed downstream. Read by `_pilot_had_no_shipping_tail`.
        PILOT_SHIPPING_TAIL="absent"
        # mika#2636 (L1.e) — PORTE 3 : on pose la taille estimée du plan servi,
        # et on ne refuse JAMAIS. GLOBALES par le précédent exact de cette même
        # fonction — `_PLAN_CALLOUT_REFUSAL` et `PILOT_SHIPPING_TAIL` le sont
        # déjà, et pour la même raison (`PLAN_PATH` y est `local`).
        #
        # `_PLAN_SIZE_PLAN_PATH` est le DISCRIMINANT d'émission : il n'est posé
        # que sur cette branche, donc un dispatch de revise ou un `/mika` sans
        # plan-on-branch n'émet aucune ligne de taille — la question n'y a pas de
        # sens. Posé APRÈS la validation d'existence du fichier, parce qu'un
        # chemin de callout qui ne correspond à rien dans le worktree n'est pas
        # un plan à mesurer.
        _PLAN_SIZE_PLAN_PATH="$PLAN_PATH"
        _PLAN_SIZE_TOTAL=$(_plan_size_total_loc "$WORKTREE_DIR/$PLAN_PATH")
        # mika#3121 (R1/D1) — LE PLAN SERVI EST UN FAIT PUBLIÉ PAR SON PRODUCTEUR.
        # Ce site est le seul qui DÉCIDE quel plan un pilote exécute ; il publie
        # donc ce chemin, au lieu de laisser un lecteur en aval le reconstruire.
        # Globale par le même précédent exact que ses deux voisines ci-dessus
        # (`PLAN_PATH` est `local` ici). Vide = « aucun plan n'est servi », qui
        # est le cas nominal de `dev-groom` et du repli `/mika`.
        #
        # Ce n'est PAS une lecture de `_PLAN_SIZE_PLAN_PATH`, bien que les deux
        # vaillent la même chaîne : ce voisin est le discriminant d'émission de
        # la LIGNE DE TAILLE, lue après le vol, tandis que celle-ci est le
        # discriminant d'une PORTE (`_confront_launch_plan`), lue avant. Les
        # fusionner ferait du désarmement de la porte un effet de bord de
        # l'édition de l'estimation.
        _LAUNCHED_PLAN_PATH="$PLAN_PATH"
        echo "Plan-on-branch detected: overriding entry command to '/ce-work $PLAN_PATH'" >&2
    else
        echo "Plan-on-branch callout found but file not in worktree: $WORKTREE_DIR/$PLAN_PATH — falling back to /mika" >&2
    fi
}

# ─────────────────────────────────────────────────────────────────────────────
# _confront_launch_plan — le plan lancé vs ce qu'`origin` porte (mika#3121)
#
# `_detect_plan_on_branch` ci-dessus décide quel plan un pilote exécute sur la
# seule condition `-f "$WORKTREE_DIR/$PLAN_PATH"`. Cette condition mesure
# l'existence d'un fichier dans un worktree ; elle ne mesure RIEN de ce
# qu'`origin` porte. Deux incidents sont passés par ce trou, et ce ne sont pas
# la même confrontation manquante :
#
#   * 17/11 (mika#1727 V3c-2b) — le pilote est parti sur le plan rev 2 NON
#     COMMITTÉ du worktree, hérité de la boucle de révision ; `origin` portait
#     le plan de HALTE. Confrontation A : le plan lancé vs le plan poussé.
#   * 09/11 (mika#1727 après V2b-1b) — le callout nommait le plan d'une tranche
#     DÉJÀ LIVRÉE, fondue dans `main`, et le pilote est parti dessus sur la
#     branche d'une tranche neuve. Confrontation B : le plan lancé vs la
#     tranche de la branche nommée.
#
# TROIS MESURES, et c'est tout ce que cette fonction écrit de neuf — le motif
# `fetch refs/heads/<b>:refs/<ns>/<b>` puis `rev-parse <ref>:<path>` tourne déjà
# en production dans `_committed_plan_on_branch` (:5020) et la comparaison
# branche-vs-main dans `_plan_provenance` (:4949).
#
#   W  — le contenu SERVI : `hash-object` du fichier du worktree.
#   Bb — ce que la BRANCHE NOMMÉE porte sur `origin`, au même chemin.
#   Bm — ce qu'`origin/main` porte au même chemin.
#
# UN ESPACE DE REFS DÉDIÉ, `refs/dispatch-launch/<branch>`, et non celui de la
# porte de grooming : un dispatch `groom` et un dispatch `implement` tournent en
# parallèle sur un même agent depuis mika#1001, donc partager la ref rendrait la
# mesure de l'un attribuable à l'autre. Deux espaces, deux populations. Le
# `--force` est requis — la ref est réécrite à chaque vol.
#
# POURQUOI `_plan_provenance` NE PEUT PAS SERVIR ICI, bien qu'elle mesure déjà
# le discriminant de B : son doc-comment déclare « Describes, never decides.
# Deliberately NOT a gate condition », et ce refus est JUSTE pour la porte de
# grooming qu'elle sert (y bloquer sur l'héritage re-échouerait les tickets,
# KTD1). Le discriminant existait ; aucun site ne l'appliquait à la porte de
# LANCEMENT.
#
# LE REFUS EST UNE HALTE, JAMAIS UN `auto_skipped`. Un `auto_skipped` résout la
# parente en `completed` parce que là-bas le refus EST un résultat correct — le
# ticket est groomé. Ici le ticket n'est PAS implémenté, et le marquer
# `completed` le retirerait du compte des vraies pannes. D'où la bannière de
# halte déjà en service (`_branch_reuse_gate`, la porte de rebase), lue par
# `parse_dispatch_halt_status`, qui rend la parente `failed`.
#
# Rend 0 quand le vol peut partir, non-zéro sinon avec `RESULT` posé. L'appelant
# fait `exit 1` — voir le site d'appel.
_confront_launch_plan() {
    # Un seul point d'étranglement, et il est MUET quand la question n'a pas de
    # sens. La globale posée par son producteur couvre d'un seul terme
    # `dev-groom` (qui ne sert aucun plan), le repli `/mika` (callout illisible
    # ou fichier absent du worktree) et le dispatch de révision. Pas de test sur
    # `$SKILL` : la question est « un plan est-il servi ? », et la globale EST
    # cette réponse.
    [ -n "${_LAUNCHED_PLAN_PATH:-}" ] || return 0

    local plan="$_LAUNCHED_PLAN_PATH"
    local branch="${BRANCH:-}" repo="${REPO:-}" ticket="${ISSUE_NUM:-}"
    local launch_ref="refs/dispatch-launch/${branch}"
    local w="" bb="" bm="" heads="" verdict="" remedy=""
    local ls_rc=0 fetch_rc=0

    # Le fetch tourne dans `$WORKTREE_DIR` : le worktree partage le `common-dir`
    # du sous-dépôt (`git worktree add` depuis `$SUB_REPO_DIR`), donc la ref
    # écrite y est visible et `origin/main` y est déjà résolu par
    # `_set_up_worktree`. Aucune seconde racine à passer.
    w=$(git -C "$WORKTREE_DIR" hash-object "$plan" 2>/dev/null)

    # « Je n'ai pas pu regarder » n'est pas « tout va bien » : une branche
    # ABSENTE d'`origin` est une mesure, une forge INJOIGNABLE n'en est pas une,
    # et c'est le code de sortie de `ls-remote` qui les sépare. Sans cette
    # séparation les deux populations ne seraient pas soustrayables (mika#2205),
    # et le taux de refus ne se lirait plus.
    heads=$(git -C "$WORKTREE_DIR" ls-remote --heads origin "$branch" 2>/dev/null) || ls_rc=$?

    if [ "$ls_rc" -eq 0 ] && [ -n "$heads" ]; then
        git -C "$WORKTREE_DIR" fetch --quiet --force origin \
            "refs/heads/${branch}:${launch_ref}" 2>/dev/null || fetch_rc=$?
        if [ "$fetch_rc" -eq 0 ]; then
            bb=$(git -C "$WORKTREE_DIR" rev-parse --quiet --verify "${launch_ref}:${plan}" 2>/dev/null)
            bm=$(git -C "$WORKTREE_DIR" rev-parse --quiet --verify "origin/main:${plan}" 2>/dev/null)
        fi
    fi

    # --- La table des issues, et l'ordre dans lequel elle est évaluée --------
    #
    # L'ordre importe, parce que deux conditions peuvent être vraies ensemble.
    # Le nom de l'issue ET sa route de retour sont posés dans la MÊME branche :
    # un refus sans remède se fait désarmer, et chaque nom n'apparaît ainsi
    # qu'une fois dans le corps — ce que la cardinalité du test épingle.
    if [ "$ls_rc" -ne 0 ] || [ "$fetch_rc" -ne 0 ] || [ -z "$w" ]; then
        # PREMIER, parce que toute mesure en aval serait un vide interprété
        # comme une absence. Un `w` vide y est rangé pour la même raison : le
        # fichier a été validé présent par le producteur, donc ne pas pouvoir le
        # hacher est une non-mesure, pas une divergence.
        verdict="launch_plan_unmeasured"
        remedy="Return route: nothing to fix in the repository — re-dispatch ${repo}#${ticket} when the forge answers."
    elif [ -z "$heads" ] || [ -z "$bb" ]; then
        # `ls-remote` a répondu et ne rend rien (la branche n'est pas sur
        # `origin`), ou la branche y est et le chemin n'est pas dans son arbre.
        verdict="launch_plan_absent_on_origin"
        remedy="Return route: re-groom (re-apply the \`ready\` label) so the body callout names a plan that origin carries on ${branch}, then re-dispatch ${repo}#${ticket}."
    elif [ "$w" != "$bb" ]; then
        # CONFRONTATION A — la forme du 17/11.
        verdict="launch_plan_not_pushed"
        remedy="Return route: the plan that was judged is not the one origin carries — commit and push ${plan} on ${branch}, then re-dispatch ${repo}#${ticket}."
    elif [ "$bb" = "$bm" ]; then
        # CONFRONTATION B — la forme du 09/11 : `W == Bb == Bm`, donc le plan
        # servi n'est pas une production de cette branche, il est hérité de
        # `main`. Équivalent mesurable : `git log origin/main..<branch> --
        # <plan>` est vide. Le faux positif à l'esprit — « plan fondu dans
        # `main` par une PR Refs, ticket re-dispatché sur une branche neuve » —
        # n'est pas une exception à excepter : le callout y pointe un plan
        # LIVRÉ, donc le refus est le bon comportement, et c'est exactement
        # l'incident du 09/11.
        verdict="launch_plan_inherited_from_main"
        remedy="Return route: the body callout names a plan already merged into main — re-groom (re-apply the \`ready\` label), which rewrites the callout, then re-dispatch ${repo}#${ticket}."
    else
        verdict="nominal"
    fi

    # LE RELEVÉ A UN DÉNOMINATEUR. Émise sur TOUTES les branches, `nominal`
    # comprise : sans elle, « aucun vol n'a été refusé » et « la garde ne tourne
    # pas » rendent les mêmes octets (mika#2293 / mika#3050 / mika#2205). Son
    # ABSENCE signifie un binaire antérieur à ce vol (mika#2340) — rien de
    # `skills/bundled/` n'est lu au runtime, donc l'instrument n'est pas vivant
    # avant `make deploy` — jamais une absence de divergence.
    echo "[dispatch-lib] launch_plan_gate: repo=${repo} ticket=${ticket} branch=${branch} plan=${plan} verdict=${verdict} w=${w:-none} bb=${bb:-none} bm=${bm:-none}" >&2

    [ "$verdict" = "nominal" ] && return 0

    # `STATUS=LAUNCH_PLAN_DIVERGED` SEULE sur la première ligne : c'est là que
    # `parse_dispatch_halt_status` la lit, par égalité et non par `contains`.
    # Le trap `EXIT` n'emballe en `HANDLER CRASH` que quand `RESULT` est vide ;
    # avec `RESULT` posé, la bannière remonte verbatim.
    RESULT="STATUS=LAUNCH_PLAN_DIVERGED
The plan this dispatch would have executed is not what origin carries on the named branch (${verdict}).
plan=${plan} branch=${branch}
W  (served, from the worktree)   = ${w:-unmeasured}
Bb (origin/${branch} at that path) = ${bb:-absent}
Bm (origin/main at that path)    = ${bm:-absent}
${remedy}
Nothing was committed, nothing was pushed, and no pilot turn was consumed."
    return 1
}

# =============================================================================
# mika#1941 — PR finalize gate (structural invariant on out-of-draft transitions)
#
# Sami directive 2026-08-22 (verbatim):
#   « fais de la preuve de review un INVARIANT DE SORTIE de lane, pas une
#   instruction de brief — concrètement : aucun PR ne quitte wip-rescue/draft
#   tant que la review multi-agent formelle n'est pas POSTÉE sur GH... Une
#   instruction se réinterprète ; un invariant structurel non. »
#
# Three checks compose the gate:
#   AC6 — Verbatim `git diff --stat origin/main..HEAD` + `gh pr view --json`
#         appended to PR body. Reviewer-authoritative ground truth. Rooted
#         in PR#1939 hand-listed-10-files → actual-13 under-count (~700
#         lines mis-reported), which triggered 30 min of sami-MPC roundtrip.
#   AC7 — Formal multi-agent review posted on GH. Rooted in mika#1676 n=1
#         signal (dispatch Agent skipped `/ce:review` despite explicit brief
#         instruction) plus the wip-rescue class (mika#1935/#1936). Structural
#         gate replaces prompt-level instruction that reinterprets under load.
#   AC8 — PR title matches fix intent (rewrites to most-recent conventional-
#         commit subject). Rooted in PR#1935 shipping as
#         `docs(plans): DoD... (#1935)` when actual content was `fix(engine):
#         phantom sweep` — squash-merge picked stale title from 2nd commit.
#
# Companion feedback memories:
#   - feedback_never_skip_ce_review
#   - feedback_prompt_enforcement_fragile
#   - feedback_estimated_counts_undercount_measured
#   - feedback_claim_type_stratifies_verification_reliability
#
# Callers: standalone via `finalize-pr` CLI wrapper (see
# `_shared/finalize-pr`), or by sourcing `dispatch-lib.sh` and invoking
# `_finalize_pr_gate <repo> <pr_num> [wt_dir]`.
# =============================================================================

# _ac8_recent_conventional_commit_title — Find the most recent commit whose
# subject matches conventional-commit format (fix|feat|refactor|chore|perf|
# test|docs|ci|build|style|revert with optional scope + optional bang). Skips
# non-conforming subjects (including `wip(...)` and `Merge ...` lines).
#
# Args:
#   $1 — worktree dir (must be a git checkout)
#
# Outputs: commit subject line on stdout, or empty when no match in last 30
# commits.
_ac8_recent_conventional_commit_title() {
    local wt_dir="$1"
    { [ -d "$wt_dir/.git" ] || [ -f "$wt_dir/.git" ]; } || return 0
    # `|| true` so grep no-match doesn't propagate through pipefail in callers
    git -C "$wt_dir" log -30 --format='%s' HEAD 2>/dev/null | \
        { grep -E '^(fix|feat|refactor|chore|perf|test|docs|ci|build|style|revert)(\([^)]+\))?!?: ' || true; } | \
        head -1
}

# _ac6_verbatim_stats_block — Produce ground-truth diff-stat + PR-view JSON
# markdown block. This is what AC6 requires in the PR body so reviewers and
# sami read measured (not recalled) file/line counts.
#
# The block is signed by a stable header line
# (`## AC6 verbatim ground truth (dispatch-lib finalize gate, mika#1941)`)
# which the gate uses for idempotency.
#
# Args:
#   $1 — worktree dir
#   $2 — PR number
#   $3 — repo (short form, e.g. "mika")
#
# Outputs: markdown block on stdout. Never fails — falls back to sentinel
# strings when git or gh commands fail (so the block is always emitted).
_ac6_verbatim_stats_block() {
    local wt_dir="$1" pr_num="$2" repo="$3"
    local stat_output pr_json
    if { [ -d "$wt_dir/.git" ] || [ -f "$wt_dir/.git" ]; }; then
        stat_output=$(git -C "$wt_dir" diff --stat origin/main..HEAD 2>&1) || \
            stat_output='<git diff --stat failed>'
    else
        stat_output='<worktree not a git repo>'
    fi
    if [ -n "$pr_num" ] && [ -n "$repo" ]; then
        pr_json=$(gh pr view "$pr_num" --repo "senara-solutions/$repo" \
            --json changedFiles,additions,deletions 2>&1) || \
            pr_json='{"error":"gh pr view failed"}'
    else
        pr_json='{"error":"pr_num or repo missing"}'
    fi
    cat <<AC6BLOCK
## AC6 verbatim ground truth (dispatch-lib finalize gate, mika#1941)

Measured — NOT recalled/estimated. Reviewers: treat these two blocks as
authoritative; any hand-listed \`Files changed\` counts elsewhere in this PR
body are informal excerpts.

### \`git diff --stat origin/main..HEAD\`

\`\`\`
$stat_output
\`\`\`

### \`gh pr view $pr_num --repo senara-solutions/$repo --json changedFiles,additions,deletions\`

\`\`\`json
$pr_json
\`\`\`
AC6BLOCK
}

# _ac7_has_formal_multi_agent_review — Detect whether a PR carries a formal
# multi-agent review posted on GitHub.
#
# Formal review detection (either path counts):
#   (a) Any review body contains one of the signature keywords (case-insensitive
#       substring): "/ce:review", "p1/p2/p3", "adversarial", "multi-agent",
#       "multi agent".
#   (b) A review is authored by a trusted reviewer identity: mika-platform-qa,
#       ce-code-review-bot, mika-arch, mika-qa (plus [bot] suffixed variants).
#
# Args:
#   $1 — repo (short form)
#   $2 — pr_num
#
# Returns:
#   0 — formal multi-agent review present
#   1 — no formal review found
#   2 — gh/jq error or invalid args
_ac7_has_formal_multi_agent_review() {
    local repo="$1" pr_num="$2"
    if [ -z "$repo" ] || [ -z "$pr_num" ]; then
        echo "_ac7_has_formal_multi_agent_review: missing repo or pr_num" >&2
        return 2
    fi
    local reviews_json
    reviews_json=$(gh api "repos/senara-solutions/${repo}/pulls/${pr_num}/reviews" 2>/dev/null) || {
        echo "_ac7_has_formal_multi_agent_review: gh api failed for repo=$repo pr=$pr_num" >&2
        return 2
    }
    if ! printf '%s' "$reviews_json" | jq -e 'type == "array"' >/dev/null 2>&1; then
        echo "_ac7_has_formal_multi_agent_review: unexpected reviews payload shape" >&2
        return 2
    fi
    # Path (a): signature keyword in body (case-insensitive substring)
    if printf '%s' "$reviews_json" | jq -e '
        map(select(
            ((.body // "") | ascii_downcase) as $b |
            ($b | contains("/ce:review")) or
            ($b | contains("p1/p2/p3")) or
            ($b | contains("adversarial")) or
            ($b | contains("multi-agent")) or
            ($b | contains("multi agent"))
        )) | length > 0
    ' >/dev/null 2>&1; then
        return 0
    fi
    # Path (b): trusted reviewer identity
    if printf '%s' "$reviews_json" | jq -e '
        map(select([
            (.user.login // "")
        ] | inside([
            "mika-platform-qa", "ce-code-review-bot",
            "mika-arch", "mika-qa",
            "mika-arch[bot]", "mika-qa[bot]",
            "mika-platform-qa[bot]"
        ]))) | length > 0
    ' >/dev/null 2>&1; then
        return 0
    fi
    return 1
}

# _finalize_pr_gate — Structural invariant gate on PR-out-of-draft transitions
# (mika#1941). Applies AC6+AC7+AC8 before a PR may leave draft/wip-rescue.
#
# Behavior:
#   AC8 — rewrite PR title to most-recent conventional-commit subject when it
#         differs from the current title. No-op when no conv-commit is found in
#         the last 30 commits.
#   AC6 — append the verbatim git-stat + gh pr view JSON block to the PR body.
#         Idempotent: skips re-append when the AC6 header signature is already
#         present in the body.
#   AC7 — check for formal multi-agent review; when absent, add the
#         `needs-multi-agent-review` label + return exit 1 so the caller
#         (wip_rescue auto-resume, correctif Agent, operator) can auto-heal
#         or bail-to-human. When present, remove the label if it was set.
#
# Args:
#   $1 — repo (short form)
#   $2 — pr_num
#   $3 — worktree dir (default: $PWD)
#
# Exit codes:
#   0 — all three gates green (AC6+AC8 applied, AC7 present)
#   1 — AC7 review missing (AC6+AC8 still applied; caller must gate un-draft)
#   2 — invalid args
#   3 — gh CLI failure on title/body update
_finalize_pr_gate() {
    local repo="$1" pr_num="$2" wt_dir="${3:-$PWD}"
    if [ -z "$repo" ] || [ -z "$pr_num" ]; then
        echo "_finalize_pr_gate: missing repo or pr_num" >&2
        return 2
    fi

    # AC8 — title-gate
    local new_title current_title
    new_title=$(_ac8_recent_conventional_commit_title "$wt_dir")
    current_title=$(gh pr view "$pr_num" --repo "senara-solutions/$repo" \
        --json title --jq '.title' 2>/dev/null) || {
        echo "_finalize_pr_gate: gh pr view (title) failed for repo=$repo pr=$pr_num" >&2
        return 3
    }
    if [ -n "$new_title" ] && [ "$new_title" != "$current_title" ]; then
        echo "_finalize_pr_gate: AC8 rewriting title: '$current_title' -> '$new_title'" >&2
        gh pr edit "$pr_num" --repo "senara-solutions/$repo" --title "$new_title" >/dev/null 2>&1 || {
            echo "_finalize_pr_gate: AC8 title update failed" >&2
            return 3
        }
    fi

    # AC6 — verbatim stats footer (refresh-in-place: strip stale block if
    # present, then append fresh. Idempotent on unchanged git-stat content;
    # correctly refreshes after rebase / new commits — the founding-incident
    # class this gate exists to prevent.)
    local current_body
    current_body=$(gh pr view "$pr_num" --repo "senara-solutions/$repo" \
        --json body --jq '.body' 2>/dev/null) || {
        echo "_finalize_pr_gate: gh pr view (body) failed for repo=$repo pr=$pr_num" >&2
        return 3
    }
    # Strip any prior AC6 block by finding the horizontal-rule separator that
    # immediately precedes the AC6 header and cutting from there to end.
    # The gate always appends its block LAST, so end-cut is safe.
    local stripped_body
    if grep -qF -- 'AC6 verbatim ground truth (dispatch-lib finalize gate, mika#1941)' <<<"$current_body"; then
        # Two-pass strip:
        #   1. awk exit-on-marker cuts everything from the AC6 header line to EOF
        #   2. awk end-trim removes trailing blank lines + trailing `---` separator
        # The gate always appends the block LAST, so end-cut is safe.
        stripped_body=$(printf '%s' "$current_body" | awk '
            /^## AC6 verbatim ground truth \(dispatch-lib finalize gate, mika#1941\)$/ { exit }
            { print }
        ' | awk '
            { lines[NR] = $0 }
            END {
                n = NR
                while (n > 0 && (lines[n] ~ /^[[:space:]]*$/ || lines[n] == "---")) n--
                for (i = 1; i <= n; i++) print lines[i]
            }
        ')
    else
        stripped_body="$current_body"
    fi
    local stats_block new_body
    stats_block=$(_ac6_verbatim_stats_block "$wt_dir" "$pr_num" "$repo")
    new_body="${stripped_body}

---

${stats_block}"
    echo "_finalize_pr_gate: AC6 refreshing verbatim ground-truth block" >&2
    gh pr edit "$pr_num" --repo "senara-solutions/$repo" --body "$new_body" >/dev/null 2>&1 || {
        echo "_finalize_pr_gate: AC6 body update failed" >&2
        return 3
    }

    # AC7 — formal multi-agent review presence gate
    _ac7_has_formal_multi_agent_review "$repo" "$pr_num"
    local ac7_rc=$?
    case "$ac7_rc" in
        0)
            # Green — remove `needs-multi-agent-review` if previously added
            gh pr edit "$pr_num" --repo "senara-solutions/$repo" \
                --remove-label "needs-multi-agent-review" >/dev/null 2>&1 || true
            return 0
            ;;
        1)
            echo "_finalize_pr_gate: AC7 formal multi-agent review MISSING on PR #$pr_num — adding needs-multi-agent-review label" >&2
            gh pr edit "$pr_num" --repo "senara-solutions/$repo" \
                --add-label "needs-multi-agent-review" >/dev/null 2>&1 || true
            return 1
            ;;
        *)
            echo "_finalize_pr_gate: AC7 check errored (rc=$ac7_rc)" >&2
            return 3
            ;;
    esac
}

# --- Public API ---

# Single entrypoint. No args — entry command is derived from the $SKILL field
# in the input JSON via the case switch below.
# Reads JSON from process stdin (fd 0) — inherited from the calling handler script.
# Sets up worktree, scrubs env, invokes relay, installs EXIT trap, runs claude-pilot.
# Delivers result via callback when complete.
dispatch_claude_pilot() {
    # --- Diagnostic trace (mika#887) ---
    TRACE_FILE="/tmp/dev-pilot-trace-$$.log"
    # Restrict trace file to owner-only (0600) to prevent local users from reading
    # secrets that may appear in the trace before _setup_gh_auth's set+x guard (mika#903).
    _umask_prev=$(umask)
    umask 077
    exec 9>>"$TRACE_FILE" 2>/dev/null || exec 9>/dev/null
    umask "$_umask_prev"
    BASH_XTRACEFD=9
    set -x

    # Ensure ~/.local/bin is in PATH (mika CLI needed for callback delivery)
    export PATH="$HOME/.local/bin:$PATH"

    # Dependency checks
    command -v jq >/dev/null 2>&1 || { echo "Error: jq is required but not installed" >&2; exit 1; }
    command -v mika >/dev/null 2>&1 || { echo "Error: mika CLI is required but not in PATH" >&2; exit 1; }
    command -v claude-pilot >/dev/null 2>&1 || { echo "Error: claude-pilot CLI is required but not in PATH" >&2; exit 1; }

    # mika#2981 — le plan que la preuve de groom nommera, remis à vide ICI.
    #
    # `_write_canonical_callout` l'affecte quand il a validé un chemin ; la
    # frappe `Outcome: PLAN_GROOMED` plus bas le suffixe quand il est non vide.
    # La remise à vide en tête du dispatch est ce qui empêche une valeur d'un
    # dispatch antérieur de survivre dans l'environnement et de faire porter à
    # une preuve le plan d'un AUTRE vol — exactement le défaut que mika#2981
    # ferme, réintroduit par le haut.
    GROOM_CALLOUT_PLAN=""

    # mika#3121 (D1) — le plan servi par CE dispatch, remis à vide ici pour la
    # même raison exactement : la porte `_confront_launch_plan` lit la globale
    # comme la réponse à « un plan est-il servi ? ». Une valeur héritée de
    # l'environnement d'un dispatch antérieur ferait confronter le plan d'un
    # AUTRE vol — ou armerait la porte sur un `dev-groom` qui ne sert rien.
    _LAUNCHED_PLAN_PATH=""

    # The claude-pilot venv smoke test (mika#1200) used to sit HERE, and that
    # placement is the whole of mika#2634. It now runs AFTER the EXIT trap is
    # armed — see `_launcher_smoke_test` below, called a few lines down.
    #
    # The three `command -v` checks above deliberately STAY before the trap: the
    # trap delivers its callback through the `mika` CLI (completion flag
    # included) and its body uses `jq`. Moving them after would give a trap that
    # fails silently on a host missing `jq` or `mika` — one mute failure traded
    # for another. The smoke test has neither dependency at the moment it runs,
    # which is what makes it the one block that can move.
    #
    # The flag is named here in prose rather than quoted verbatim, on purpose:
    # the mika#1996 delivery-site guard in test-dispatch-lib.sh scans function
    # bodies for that literal WITHOUT stripping comments, so quoting it inside
    # `dispatch_claude_pilot` makes this function read as a third callback
    # emitter. Measured on this very edit — the mika#2050 class, where a text
    # *about* a signal is counted as the signal.

    # mika-platform root — base for sub-repo resolution.
    #
    # `PLATFORM_DIR` is the name the dispatch child receives, relayed from the
    # operator's `MIKA_PLATFORM_DIR` by `inject_platform_dir_env` (mika#2536).
    # The prefixed form was a DEAD branch: `sandboxed_pilot_env` does
    # `env_clear()` then copies back a positive allowlist that refuses every
    # `MIKA_*`, so `${MIKA_PLATFORM_DIR:-…}` could only ever take its fallback.
    # Self-referential assignment with a default IS the canonical operator-knob
    # shape, and it is what the mika#2508 scan's term 4bis recognizes — the read
    # is not evicted by the write, so the name stays in the population the relay
    # has to cover.
    PLATFORM_DIR="${PLATFORM_DIR:-$HOME/workspace/mika-platform}"
    PLATFORM_DIR=$(cd "$PLATFORM_DIR" 2>/dev/null && pwd -P) || PLATFORM_DIR="${PLATFORM_DIR:-$HOME/workspace/mika-platform}"
    PLATFORM_REPO_NAME=$(basename "$PLATFORM_DIR")

    # Initialize callback guard
    CALLBACK_SENT=0
    # mika#2155: the EXIT trap reads this; it must exist even when
    # _set_up_worktree was never reached.
    ISSUE_SEAT_CLAIMED=0

    _parse_input_json

    # Install EXIT trap for crash-recovery callback delivery
    trap '_dispatch_lib_exit_trap' EXIT
    # Install TERM trap for cancel discriminator (mika#749)
    trap '_dispatch_lib_term_trap' TERM

    # claude-pilot venv smoke test (mika#1200), AFTER the trap since mika#2634.
    #
    # It forces the import chain that imports yaml (and every other dependency)
    # to actually execute. Relies on cli.py keeping its imports at module top
    # level — if cli.py is ever refactored to lazy-import .agent / .permissions
    # inside main(), THIS smoke test silently stops detecting the failure class.
    # See mika/docs/plans/2026-05-18-001-bug-dev-groom-pilot-empty-handed-plan.md
    # § Phase 0 Pin / cli.py invariant.
    #
    # ── mika#2634: why this block sits HERE and not thirteen lines up ────────
    #
    # It used to run BEFORE `trap '_dispatch_lib_exit_trap' EXIT`, and that is
    # the whole of the measured defect. On 2026-10-02 a pip-user install
    # rewrote `~/.local/bin/claude-pilot`'s shebang to the SYSTEM python, so
    # `claude-pilot` raised `ModuleNotFoundError` at startup. A broken shebang
    # does NOT fail `command -v claude-pilot` — the file exists and is
    # executable — it fails `claude-pilot --help`, i.e. exactly this block. The
    # old `exit 1` therefore fired before any trap existed: **no callback was
    # delivered**, the task stayed non-terminal, and the engine wrote
    # `tasks.result = "Process Exit code: 1: "` with an empty stderr. Three
    # dispatches died that way over 2 h 45 and nothing raised an alarm; the
    # diagnostic below — written word for word for this failure in mika#1200 —
    # reached nobody.
    #
    # Now the trap is armed, so the callback IS delivered, the task becomes
    # terminal, and the `RESULT` posed below carries both halves of AC3: the
    # prescriptive remedy, and (via the trap's trace tail) the interpreter's
    # own `ModuleNotFoundError`.
    # The interpreter's own diagnosis goes to a FILE this block owns, not to the
    # trace window — and `timeout` stays in command position.
    #
    # Two measurements shaped this line, and both are worth keeping.
    #
    # (1) `2>&9` — sending the smoke test's stderr to the trace file and letting
    # the EXIT trap's `tail -50` carry it to the callback — is INSUFFICIENT.
    # `set -x` is active, so that window is consumed by the trace of this block
    # itself (the `RESULT=` assignment below is ~30 traced lines) plus the trap's
    # own commands before it reads the file (`_release_issue_seat` alone is 12).
    # The traceback is written before all of that, so it falls out of the last
    # fifty lines, and AC3's "the cause is persisted" half would have shipped
    # broken while looking delivered.
    #
    # (2) The natural fix — `_VAR=$(timeout 15 claude-pilot --help 2>&1 >/dev/null)`
    # — makes this site VANISH from the mika#2496 launch-site scan, whose
    # predicate anchors `timeout` after `^` or `;` and counts the venv smoke test
    # as one of its four chokepoints. Measured: the count fell 4 → 3 and the scan
    # said so, which is that guard doing exactly its job ("a renamed, reordered,
    # or added launch point turns red instead of evaporating"). A command
    # substitution is neither anchor, so no capturing form keeps the site
    # visible — hence the file.
    _SMOKE_ERR_FILE="${TMPDIR:-/tmp}/mika-launcher-smoke-$$.err"
    if ! timeout 15 claude-pilot --help >/dev/null 2>"$_SMOKE_ERR_FILE"; then
        # Scrubbed because a Python traceback prints full module paths and the
        # callback crosses a user-facing channel — the same discipline the trap
        # applies to every tail it appends (mika#903).
        _SMOKE_STDERR=$(tail -c 4000 "$_SMOKE_ERR_FILE" 2>/dev/null | _scrub_secrets_from_output)
        rm -f "$_SMOKE_ERR_FILE"
        # Absent, never rendered as an empty block: a launcher that said nothing
        # and a capture that failed must not read as the same thing.
        : "${_SMOKE_STDERR:=(the launcher wrote nothing on its stderr)}"
        # Residual risk, NAMED rather than treated: this capture is interpolated
        # into the RESULT below, so a launcher printing one of the six retryable
        # patterns (`HANDLER CRASH`, `PIPELINE FAILURE:`, …) would put this
        # terminal callback back into the replay population. The population is
        # an interpreter's startup diagnostics, where none of those strings
        # occurs, and filtering the capture to be safe would risk amputating the
        # very cause it exists to carry — the worse trade of the two.

        # fd 9 and NOT fd 2, for the forensic copy.
        #
        # `exec 9>>"$TRACE_FILE" 2>/dev/null` at the top of this function is an
        # `exec` WITHOUT a command, so its redirections apply to the current
        # shell PERMANENTLY: fd 2 has been `/dev/null` ever since. This is not a
        # discovery — `_halt_family`'s comment states it textually (mika#903) —
        # what was missing is the link to "the pre-flight writes its diagnostic
        # into the void", which is why `stderr_bytes: 0` looked like "there was
        # nothing to say".
        echo "dispatch-lib: launcher_smoke_test FAILED — \`claude-pilot --help\` exited non-zero (mika#2634); cause carried in RESULT" >&9

        # Terminal marker, NOT `HANDLER CRASH` — and that distinction is the
        # measured half of this fix. `HANDLER CRASH` is in the population
        # `self-dev-callback/system_prompt.md` invites to replay ("To retry,
        # call `run_claude_pilot` normally") and that `_gate_non_empty_cycle`
        # greps next to `PIPELINE FAILURE:`. A broken launcher replayed is
        # exactly the loop mika#2545 had to close for an escalated groom: every
        # retry dies the same way until the HOST is repaired, and no retry
        # budget bounds it. The pattern reproduced here is mika#2545's, verbatim
        # — a terminal `Outcome:` line, tested before the replay branches.
        #
        # `LAUNCHER DEAD` leads the RESULT so the EXIT trap's trace-tail `case`
        # recognises it; none of the six retryable patterns
        # (`PIPELINE FAILURE:`, `STRUCTURAL VIOLATION:`, `HANDLER CRASH`,
        # `^STATUS=CANCELLED`, `^Outcome: PIPELINE_INCOMPLETE`,
        # `^Outcome: ESCALATE`) appears anywhere below — asserted by
        # test-dispatch-lib.sh rather than left to a reading.
        RESULT="LAUNCHER DEAD (exit ${_EXIT_LAUNCHER_DEAD}, mika#2634) — the claude-pilot LAUNCHER did not start. No pilot ran, no work was attempted, and every further dispatch will die the same way until the HOST is repaired.

Error: claude-pilot venv is broken — \`claude-pilot --help\` exited non-zero.

What the launcher said (its own stderr, last 4 KB — this is the line that
identifies the cause at a glance):
${_SMOKE_STDERR}

Two causes have been measured, and they have different remedies:

  (a) pyproject.toml changed in claude-pilot-py without an accompanying
      \`uv tool install\` to re-sync dependencies. Editable installs pick up new
      source automatically but do NOT auto-install new declared dependencies.
      Reference: mika#1200.

  (b) the \`~/.local/bin/claude-pilot\` entry point was rewritten by a
      \`pip install -e\` of the claude-pilot repo. Its entry_points.txt declares
      \`claude-pilot\` as a console_script, so ANY pip-user editable install
      re-writes that path with the shebang of whichever python ran pip —
      silently taking the path over from \`uv tool\`. Measured 2026-10-02:
      shebang \`#!/usr/bin/python3.14\` instead of the uv-tool venv python, and
      \`ModuleNotFoundError: No module named 'claude_pilot'\` on every launch.
      Reference: mika#2634.

To restore the loop (covers both causes):
    cd <mika-platform-root> && uv tool install --reinstall --force --editable ./claude-pilot-py

Then verify the entry point points at the venv python, not the system one:
    head -1 ~/.local/bin/claude-pilot

This dispatch is TERMINAL: do not retry it. A retry cannot change the verdict
and burns a dispatch slot.

Outcome: LAUNCHER_DEAD"
        exit "$_EXIT_LAUNCHER_DEAD"
    fi
    # Nominal path: the launcher answered, so the capture file is an empty
    # leftover. Removed here rather than in the EXIT trap, which does not know
    # this name and must not grow a fifth cleanup for a file whose whole life
    # is these four lines.
    rm -f "$_SMOKE_ERR_FILE"

    _validate_inputs

    # PER-SKILL DISPATCH MAPPING (mika#932 origin, mika#1173 per-tool revert)
    # Each arm maps a SKILL value to its slash-command entry point. After the
    # mika#1173 revert, each dispatch skill owns its own tool (dev-pilot →
    # run_claude_pilot, dev-groom → run_claude_pilot_groom), so a given arm
    # fires only when the matching tool's handler sources this lib.
    # Adding a new dispatch sibling requires:
    #   1. Create the skill's tools.json registering its own tool name.
    #   2. Create the skill's handlers/run.sh that sources this lib and calls
    #      dispatch_claude_pilot.
    #   3. Add a new arm below mapping its SKILL value → ENTRY_COMMAND.
    #   4. Add the skill to the relevant well-known agent allowlist
    #      (well_known_agents.rs MIKA_*_IDENTITY).
    #   5. Update self-dev/system_prompt.md to teach mika-dev when to dispatch.
    # Threshold for refactor: if N>5 dispatch skills, consider engine-side
    # routing helpers. Until then, the case switch is the contract.
    local ENTRY_COMMAND
    case "$SKILL" in
      dev-pilot)
        ENTRY_COMMAND="/mika"
        # mika#2492: declare the pilot's shipping perimeter at the site that
        # decides it. `/mika` carries plan → work → review → … → git push +
        # gh pr create, so this pilot is expected to open its own PR and a
        # commit-without-PR really is a truncation. `_detect_plan_on_branch`
        # overwrites this with `absent` when it overrides the entry command.
        PILOT_SHIPPING_TAIL="present"
        # mika#940: signal claude-pilot to fail the session if `gh pr create`
        # is never invoked. Caught by the source-level pipeline_incomplete
        # detection in claude-pilot-py (Unit 2). Defense-in-depth against the
        # premature-EndTurn family observed on 2026-05-02 (mika#931, #938,
        # #939) — the model emits `[done] Success` after Edit-heavy phases
        # before reaching git push + gh pr create.
        export CLAUDE_PILOT_REQUIRE_PR=1
        ;;
      dev-groom)
        # As of mika#1271 sub-PR 8: autonomous-loop pilot uses /mika-groom-plan-only
        # (content-only — generate plan, commit, push, exit). Architect convergence
        # + canonical body-callout write are owned by dispatch-lib's _iterate_groom_loop
        # below. /mika-groom-ticket remains the operator-facing full pipeline
        # (Phase 1-6 + architect + body callout + comment) and is unchanged.
        ENTRY_COMMAND="/mika-groom-plan-only"
        # Early-exit guard (mika#1097 Layer B): dev-groom sessions MUST produce
        # tool calls (at minimum: gh issue view, git worktree, /ce:plan, git commit/push).
        # If the session exits "success" with fewer than this threshold, claude-pilot
        # re-prompts once; a second early-exit emits early_exit_zero_action.
        # Threshold unchanged from /mika-groom-ticket — /mika-groom-plan-only still
        # produces 5+ tool calls (issue view, /ce:plan, file edits, git add/commit/push).
        export CLAUDE_PILOT_MIN_TOOL_CALLS="${CLAUDE_PILOT_MIN_TOOL_CALLS:-3}"
        # mika#3188 — THE ONLY ARMING SITE of the inherited-plan filter, and it
        # names the skill. A plan this groom neither wrote nor touched is not
        # its product: on a multi-slice ticket the merged slices' plans are in
        # the worktree by inheritance from `main`, and a groom that wrote
        # nothing was handed one of them, skipped the Class C refusal text and
        # certified GROOMED a session that produced nothing (2026-11-28,
        # mika#3178 slice 4, twice). The filter belongs to the PRODUCER of that
        # callout; the `already_groomed` gate keeps its own question and its own
        # fail-open (KTD1 — see `_plan_provenance`), which is why no call to
        # `_find_issue_plan` exists anywhere on that gate's path.
        #
        # Not exported: it is read in-process by `_find_issue_plan`, never by a
        # child. One line to arm, one line to revert.
        FIND_ISSUE_PLAN_REQUIRE_PRODUCED=1
        ;;
      *) echo "Unknown skill: $SKILL" >&2; exit 1 ;;
    esac
    _setup_gh_auth
    _scrub_env
    _set_up_worktree
    _detect_plan_on_branch
    _handle_dry_run
    # mika#3121 (D6) — la porte de lancement, ENTRE le dry-run et le pilote, et
    # aucune autre position n'achète les deux propriétés : `_handle_dry_run`
    # RETIRE le worktree puis `exit 0`, donc être APRÈS lui dispense la porte de
    # connaître la sémantique du dry-run et lui évite de refuser un dispatch qui
    # n'allait jamais partir ; être AVANT `_run_claude_pilot` est ce qui fait de
    # l'arrêt un pré-vol — aucun tour de pilote n'est consommé.
    #
    # `exit 1` et non `return 1`, comme `_branch_reuse_gate` et la porte de
    # rebase : `RESULT` est posé, et c'est la sortie du processus qui le fait
    # remonter au callback. Le siège de ticket réclamé par `_set_up_worktree`
    # (mika#2155) est rendu par le trap `EXIT`, qui tourne aussi sur `exit 1`.
    _confront_launch_plan || exit 1
    _run_claude_pilot "$ENTRY_COMMAND"

    # mika#1318 — pilot push guard (defense-in-depth). Called unconditionally;
    # skill-scoping is internal (early-return for non-dev-groom). If violation
    # detected, poison RESULT and skip iterate loop + push — deliver callback
    # immediately so mika-dev receives the violation.
    if ! _check_pilot_force_push; then
        RESULT="STRUCTURAL VIOLATION: pilot push detected (mika#1318). The dev-groom pilot pushed to the remote during its session — this is a scope-of-authority violation. Push is dispatch-lib's responsibility, not the pilot's.

Evidence: ${PUSH_VIOLATION_EVIDENCE}

Outcome: PIPELINE_INCOMPLETE — push violation

${RESULT}"
        _deliver_callback
        return
    fi

    # mika#1271 — iterate-loop state machine (always-on for dev-groom).
    # Invokes mika-arch first-pass on the plan-on-branch, then second-pass on READY
    # or ITERATE-then-revise; on GROOMED writes the canonical body callout via
    # _write_canonical_callout (idempotent vs. the pilot's organic write); on ESCALATE
    # appends a structured PIPELINE FAILURE marker to RESULT.
    #
    # As of sub-PR 7b the Class D recovery shim is retired — dispatch-lib's
    # iterate loop + canonical writer is the sole structural authority for the
    # body callout. The pilot's organic write in the dev-groom skill prompt
    # remains as a fallback until the dev-groom-prompt-update follow-up
    # ships. See docs/plans/2026-05-25-009-feat-1271-class-d-shim-retire-plan.md.
    # mika#1772: skip convergence entirely on a terminated session — there is no
    # plan on the branch to hand the architect, and running it anyway is what
    # manufactured the "architect convergence did not complete" callback on the
    # 2026-08-28 dispatches of mika#2013.
    if [ "$SKILL" = "dev-groom" ] && [ "${PILOT_SESSION_TERMINATED:-0}" != "1" ]; then
        if _iterate_groom_loop; then
            # mika#1394: Architect converged on GROOMED — unconditionally override
            # the outcome to PLAN_GROOMED. The previous sed only matched
            # "Outcome: PLAN_COMMITTED"; on re-dispatch the plan validation block
            # may have already set PIPELINE_INCOMPLETE (e.g., plan created on a
            # prior day), making the old sed a no-op. The canonical callout was
            # written and the grooming is complete — demote any stale PIPELINE
            # FAILURE markers and set the authoritative outcome.
            #
            # mika#2077 (reprise de mika#2032) : DÉMOTION et non suppression. Le
            # `sed '/^PIPELINE FAILURE:/d'` qui était ici retirait la ligne du
            # marqueur et laissait le reste du bloc — `Session:`, `Turns:`,
            # `Halt class:` — orphelin, sans tête. Ce qui est faux sur un groom
            # convergé est le marqueur retryable, pas l'événement qu'il
            # introduisait ; la fonction retire donc la chaîne que
            # `milestone_manager::evaluator::dead_cause_of` lit, et conserve la
            # prose sous une tête qui dit « posé, puis dépassé ».
            RESULT=$(printf '%s' "$RESULT" | _demote_pipeline_failure_markers)
            # mika#2590 U5a — la ligne est posée par `_set_outcome_line`, jamais
            # plus par un `sed` non ancré doublé d'un filet non ancré.
            #
            # Le couple retiré était un piège : `sed 's/Outcome: .*/…/'` matche
            # `Outcome: ` **n'importe où dans la ligne**, donc sur un RESULT
            # portant « (status: success). Outcome: PLAN_COMMITTED » il posait le
            # marqueur en milieu de ligne ; et le filet qui suivait
            # (`grep -qF`, non ancré lui aussi) le voyait et n'ajoutait donc PAS
            # la ligne canonique. Le lecteur Rust étant désormais ancré
            # (`task_state::tasks::groom_result_convergence`), un groom
            # RÉELLEMENT convergé aurait alors été refusé — c'est le faux négatif
            # que ce ticket devait fermer dans le même commit.
            #
            # `_set_outcome_line` (mika#2492) rend « exactement une ligne
            # `Outcome:` ancrée » vraie PAR CONSTRUCTION, là où le couple ne la
            # rendait vraie que par coïncidence d'ordonnancement. Le filet
            # disparaît avec lui : il n'a plus rien à rattraper. Le traitement
            # des `PIPELINE FAILURE:` périmés au-dessus est conservé — c'est une
            # démotion depuis mika#2077, et elle ne touche aucune ligne
            # `^Outcome: `, donc cet appel reste le seul auteur de celle-ci.
            #
            # mika#2981 — la ligne porte le PLAN que ce groom a validé.
            # `_set_outcome_line` attend un corps de ligne complet (son
            # doc-comment cite déjà « Outcome: PR_OPENED — <url> ») ; cette
            # frappe était la seule des trois sans suffixe. Le suffixe est ce
            # qui lie la preuve à son vol : la porte compare le plan nommé ici
            # au plan nommé par le callout du corps COURANT.
            #
            # Repli nu quand `GROOM_CALLOUT_PLAN` est vide — c'est-à-dire sur le
            # bras `canonical_callout_failed`, où aucun chemin n'a été validé.
            # Une preuve nue reste ACCEPTÉE par la porte (grâce nommée
            # `GROOM_PROOF_UNBOUND_GRACE`, comptée par l'événement
            # `groom_proof_unbound_to_plan`) : sans ce repli la convergence
            # serait perdue, ce qui serait un faux négatif pire que le trou.
            #
            # Le corps de ligne est COMPOSÉ dans une variable, et ce n'est pas
            # un détail de style : l'assertion auto-nettoyante de la
            # Fire-Disposition exige qu'aucune frappe NUE du marqueur — le
            # marqueur passé littéralement au poseur de ligne, guillemet
            # fermante immédiate — ne subsiste dans ce fichier, pour rougir le
            # jour où quelqu'un ramène le producteur à cette forme, seul chemin
            # par lequel la grâce deviendrait la voie nominale au lieu de se
            # vider. Un `else` portant cette forme rendrait l'assertion
            # inécrivable.
            #
            # Ce commentaire ne cite donc pas la forme d'appel verbatim : la
            # garde de cardinalité d'U3c ne dépouille pas les commentaires, et
            # un texte À PROPOS du signal y serait compté COMME le signal
            # (classe mika#2050 — mesuré sur cette édition même).
            # Le suffixe est AJOUTÉ, il ne réécrit pas la valeur : le marqueur
            # garde ainsi un littéral unique dans tout le fichier, ce qui est ce
            # que la garde de cardinalité d'U3c (mika#2590) compte.
            local _groomed_outcome="Outcome: PLAN_GROOMED"
            [ -n "${GROOM_CALLOUT_PLAN:-}" ] && \
                _groomed_outcome="${_groomed_outcome} — ${GROOM_CALLOUT_PLAN}"
            _set_outcome_line "$_groomed_outcome"
        elif grep -qE '^Outcome: ESCALATE' <<<"$RESULT"; then
            # mika#2545 — an ESCALATE is already fully stamped by its producer
            # (`_escalate_groom`): the terminal marker, the verdict, the session,
            # the findings path and its own `Outcome:` line. Nothing to add, and
            # two things NOT to do.
            #
            # (a) Do not rewrite the `Outcome:` line. The `sed` below matches ANY
            #     `Outcome: .*`, so it would replace the terminal disposition with
            #     `PIPELINE_INCOMPLETE` — silently undoing the whole ticket one
            #     branch away from the fix.
            # (b) Do not prepend `PIPELINE FAILURE: grooming did not converge`.
            #     That sentence stays true for this branch's seventeen other
            #     exits; it is FALSE for an ESCALATE, which *did* converge — on a
            #     halt verdict — and its marker is what put a terminal verdict
            #     into the retryable population in the first place.
            echo "dispatch_claude_pilot: groom escalated (terminal) — preserving the producer's disposition, no retryable marker (mika#2545)" >&2
        else
            # mika#1333: propagate architect-convergence failure into RESULT.
            # Replaces the silent-tolerance pattern that caused mid-flow
            # short-circuit (plan committed but architect never ran/failed).
            # mika#1772: the reason comes from the loop, which is the only thing
            # that knows which of its 18 exits fired. The sentence that used to
            # sit here named architect convergence for all of them, including
            # the guard trips that never reach the architect.
            local _groom_reason="${GROOM_LOOP_FAILURE_REASON:-no reason recorded}"
            # Escaped for use as a sed replacement below: backslash first, then
            # the delimiter and `&` (which sed expands to the whole match).
            local _groom_reason_sed="${_groom_reason//\\/\\\\}"
            _groom_reason_sed="${_groom_reason_sed//\//\\/}"
            _groom_reason_sed="${_groom_reason_sed//&/\\&}"

            # The plan claim is measured, not asserted — but by the measurement
            # that can actually answer on this run. `_committed_plan_on_branch`
            # asks the REMOTE, and needs a `> - **Plan:**` callout in the issue
            # body to ask at all; on a first grooming neither holds — the plan is
            # committed locally and the push happens further down — so it would
            # stay silent in exactly the case the line exists for. VALID_PLAN is
            # the worktree answer `_find_issue_plan` already resolved this run.
            # Two measurements, two sentences; never one sentence for both.
            local _groom_plan_line=""
            local _groom_plan_path
            if [ -n "${VALID_PLAN:-}" ]; then
                _groom_plan_line="
Plan in worktree: ${VALID_PLAN} — the architect verdict is what is missing, not the plan."
            elif _groom_plan_path=$(_committed_plan_on_branch "$SUB_REPO_DIR" "$BRANCH" "$ISSUE_BODY" "$REPO" "$ISSUE_NUM" 2>/dev/null); then
                _groom_plan_line="
Plan on remote branch: ${_groom_plan_path} — the architect verdict is what is missing, not the plan."
            fi

            # mika#1394: match any Outcome: line (not just PLAN_COMMITTED) to
            # handle re-dispatch where PIPELINE_INCOMPLETE was already set.
            RESULT=$(printf '%s' "$RESULT" | sed "s/Outcome: .*/Outcome: PIPELINE_INCOMPLETE — ${_groom_reason_sed}/")
            # If no Outcome: line existed, append one.
            if ! grep -qF -- 'Outcome: PIPELINE_INCOMPLETE' <<<"$RESULT"; then
                RESULT="${RESULT}

Outcome: PIPELINE_INCOMPLETE — ${_groom_reason}"
            fi
            RESULT="PIPELINE FAILURE: grooming did not converge — ${_groom_reason} (_iterate_groom_loop returned non-zero).${_groom_plan_line}

${RESULT}"
        fi
    fi

    # mika#1772 (R6): suppress only the EMPTY-branch push a terminated session
    # produces — the `mode=first-push` that put a plan-less branch on origin for
    # mika#2013. The flag alone is sufficient because _pilot_left_no_work already
    # gated it on a clean tree and an unmoved HEAD: a session killed AFTER
    # committing never sets it, so its work still reaches origin. That matters —
    # _push_branch publishes any local-ahead commits regardless of exit code, and
    # the next dispatch force-removes this worktree, so a blanket skip on
    # termination would destroy the late-hang work mika#1901 describes.
    if [ "${PILOT_SESSION_TERMINATED:-0}" = "1" ]; then
        RESULT="${RESULT}

Push: SKIPPED — session terminated with no new commits; there is nothing to publish."
    else
        _push_branch
    fi

    # mika#2151: the canonical push site is behind us — whatever the net
    # rescued is now in whatever PR the branch carries, so say so on that PR.
    # Called unconditionally: the function guards itself, and its entry guard
    # returns before any `gh` call when nothing was rescued (the majority case).
    # That also covers the terminated-session branch above, which reaches here
    # having skipped the push: PILOT_SESSION_TERMINATED is only set on a clean
    # tree with an unmoved HEAD, so the net never fired and nothing is pending.
    _signal_rescue_into_open_pr

    # Unit 2 (mika#1282 + mika#1396): open a draft PR when content was rescued
    # by dispatch-lib's git-workflow ownership.
    #
    # Recovery classes:
    # - "dirty-worktree" (mika#1282 original): pilot wrote files but never committed.
    #   dispatch-lib staged + committed with wip() + pushed; this opens the PR.
    # - "commit-pushed-no-pr" (mika#1396): pilot committed AND pushed but
    #   gh pr create failed (e.g., AxiosError 5000ms timeout). Branch has the
    #   commit on origin; PR was never opened. dispatch-lib opens it.
    #
    # Runs after _push_branch (lines 558-564) and before _deliver_callback.
    # - "no-shipping-tail" (mika#2492): the pilot's perimeter never included
    #   opening a PR (`/ce-work`), and its session concluded. dispatch-lib opens
    #   the PR because that has been its job since mika#1271 — this is the
    #   NOMINAL path of the autonomous loop, not a wreck, so it carries neither
    #   the RECOVERY_PENDING marker nor the wip(mika#1383) marker commit.
    local RECOVERY_CLASS=""
    if [ "${RESCUED_DIRTY_WORKTREE:-}" = "1" ]; then
        RECOVERY_CLASS="dirty-worktree"
    elif [ -z "$PR_URL" ] && [ -n "$PRE_RUN_HEAD" ] && [ -n "$POST_RUN_HEAD" ] \
         && [ "$PRE_RUN_HEAD" != "$POST_RUN_HEAD" ] && _pilot_had_no_shipping_tail; then
        RECOVERY_CLASS="no-shipping-tail"
    elif [ -z "$PR_URL" ] && [ -n "$PRE_RUN_HEAD" ] && [ -n "$POST_RUN_HEAD" ] \
         && [ "$PRE_RUN_HEAD" != "$POST_RUN_HEAD" ] && [ "$SKILL" = "dev-pilot" ]; then
        RECOVERY_CLASS="commit-pushed-no-pr"
    fi

    # The four conditions that make a recovery PR due, evaluated ONCE. They used
    # to live directly on the opening `if`; mika#2503 needed to insert a refusal
    # ahead of that `if` without either re-indenting its ~120-line body or
    # restating the four terms in two branches, which is a divergence waiting for
    # the first editor who changes one of them.
    local _recovery_pr_due=0
    if [ -n "$RECOVERY_CLASS" ] && [ -n "$REPO" ] && [ -n "$BRANCH" ] && [ -z "$PR_URL" ]; then
        _recovery_pr_due=1
    fi

    # mika#3142: refuse to open a draft PR when the pilot DECLARED a halt.
    #
    # Four drafts — #3081, #3092, #3100, #3108 — opened on a perimeter the pilot
    # had measured against the per-flight line bound of mika#2693 and
    # deliberately refused to ship, its last word being
    # «**HALTE borne : N lignes … pour `M`**». On #3081 the draft even carried
    # `rescue-pipeline-verified: yes`, after which `auto_resume_wip_rescue_drafts`
    # (mika#1852) un-drafted it: halted work went to review with no decision.
    # `_pilot_declared_halt` (8287) is the predicate; this is its consumer.
    #
    # IT COMES FIRST OF THE THREE REFUSALS, AND THE ORDER IS LOAD-BEARING, by
    # the rule the mika#3038 comment below already writes: the three are
    # mutually exclusive through the flag the first to fire extinguishes, so
    # whichever runs first is the one that names the reason, and the most
    # specific diagnosis goes first. A declared halt is the most specific of the
    # three because it is a DECLARATION BY THE PILOT where the other two are
    # INFERENCES ON THE CONTENT. On a halted flight whose tree happened to equal
    # main's, or whose content happened to be scratch, either of the other two
    # would send the operator to examine a property of the content when the fact
    # is a decision.
    #
    # KEYED ON `_recovery_pr_due`, NEVER ON A RESCUE CLASS, and that is the
    # right perimeter rather than a convenience: a halted flight is reachable in
    # two of the classes computed above — a pilot that committed before
    # measuring lands in one (14949-14951), a pilot that halted before
    # committing in the other (14947-14948) — so a refusal keyed on either would
    # leave the other open. That is the argument of mika#2503 at 15080-15087,
    # where a fix at the class-flag site "would pass every local test and change
    # NOTHING in production".
    #
    # THE PUSH IS NOT WITHHELD, BY A DECISION AND NOT BY AN OVERSIGHT. Asked at
    # flight 2a, rendered 2026-11-25 in the ticket body: withhold the draft
    # alone, because a pushed branch nobody claims costs nothing and stays
    # recoverable, whereas leaving the work local would have the next dispatch
    # destroy it (`_set_up_worktree` force-removes the worktree — mika#1282's
    # founding fact). A halt is a pause on the work, not a rejection of it. So
    # `_push_branch` has already run (14918) and is deliberately NOT guarded —
    # which is what lets the prose below promise a pushed branch. Case W8 of the
    # suite attests the pair together: the absence of that guard, and the
    # promise that depends on it.
    #
    # AND IT POSES AN `Outcome:` LINE WHERE THE OTHER TWO DO NOT. Two structural
    # reasons. `^Outcome: PIPELINE_INCOMPLETE` is in the alternation of the
    # `empty_completion` guard (7254): a halted flight that opens no draft is
    # exactly the lean cycle that guard would banner "this cycle produced
    # nothing" (7259), which would be false — the cycle produced work, the pilot
    # declined to ship it. And on the nominal path it is the draft OPENING that
    # rewrites the line (15283), so a refusal that withholds the draft withholds
    # that rewrite too and would leave the transitory line `_post_flight_recovery`
    # posed upstream (9029-9041). This line replaces the rewrite that will not
    # happen.
    if [ "$_recovery_pr_due" = "1" ] && _pilot_declared_halt; then
        _recovery_pr_due=0
        # Convenience, never a probe: on a dispatch that succeeds
        # `spawn_long_running_exec`'s pipe is dropped unread — Signal M,
        # mika#2050 class. The operator surface is RESULT.
        echo "rescue_halt_refused: the pilot declared a halt — draft PR withheld (branch=$BRANCH, mika#3142)" >&2
        RESULT="${RESULT}
Draft PR withheld (mika#3142): the pilot declared a per-flight-bound halt as its last word, so it chose not to ship this perimeter — the absent shipping tail is a decision, not a truncated run.
Nothing was lost — branch ${BRANCH} is pushed.
The perimeter needs splitting before another flight: regroom the ticket into flights that fit the bound.
To publish it anyway: gh pr create --repo senara-solutions/${REPO} --head ${BRANCH} --base main --draft"
        _set_pr_status_line "NO_PR: pilot_halt_declared"
        _set_outcome_line "Outcome: PIPELINE_INCOMPLETE — pilot_halt_declared: the pilot declared a per-flight-bound halt; the perimeter needs splitting before another flight."
    fi

    # mika#3038: refuse to open a PR whose head tree is ALREADY `origin/main`'s.
    #
    # Four drafts since 2026-09-04 — #2197, #2702, #2899, #3034 — opened on a
    # head whose tree was byte-identical to main's, all four less than 20 minutes
    # after a merge of a PR on their own branch, all four closed by hand. Six
    # seconds after #3034 opened, `ready` was stripped off #2194 on its account:
    # a phantom draft is not inert, it moves labels.
    #
    # IT COMES BEFORE THE mika#2503 REFUSAL, AND THE ORDER IS LOAD-BEARING. The
    # two are mutually exclusive through the flag the first one to fire
    # extinguishes, so whichever runs first is the one that gets to name the
    # reason. This ticket's whole measured population is `wip()`-free work on
    # `crates/` and `docs/` — tracked top-level directories — so mika#2503 would
    # not have fired on it; but a rescue whose content IS scratch AND whose tree
    # equals main's is reachable, and on it `rescue_scratch_only` would send the
    # operator looking for a probe crate when the fact is simply that main
    # already has everything. The more specific diagnosis goes first.
    #
    # NOTHING IS LOST, AND HERE THAT IS NOT A REASSURANCE BUT A TAUTOLOGY: an
    # equal tree means no byte of this head is absent from main. The mika#2503
    # refusal has to argue the point (the commit exists, the branch is pushed);
    # this one does not need to.
    #
    # The undetermined issue falls back to the behaviour from before this ticket
    # — the draft opens — and says so in one line. That direction is the inverse
    # of `_rescue_diff_carries_work`'s for one reason: this refusal REMOVES a
    # draft, so a failed measurement must never remove one.
    local _tree_rc=0
    _branch_tree_equals_main "$WORKTREE_DIR" || _tree_rc=$?
    if [ "$_recovery_pr_due" = "1" ] && [ "$_tree_rc" -eq 0 ]; then
        _recovery_pr_due=0
        # Convenience only, not a probe: see the note on the mika#2503 refusal
        # below — on a dispatch that succeeds this stderr is dropped unread
        # (mika#2050 class). RESULT is the operator surface.
        echo "rescue_empty_tree_refused: HEAD tree equals origin/main — draft PR withheld (branch=$BRANCH, mika#3038)" >&2
        RESULT="${RESULT}
Draft PR withheld (mika#3038): the tree at HEAD is byte-identical to origin/main, so this branch adds nothing to main — the work it carried is already merged (typically by a squash of its own PR, which leaves the branch commits unmerged while their content is in main).
Nothing was lost — there is nothing to lose: no content here is absent from main.
If you believe otherwise: git -C ${WORKTREE_DIR} diff origin/main HEAD --stat"
        _set_pr_status_line "NO_PR: rescue_adds_nothing_to_main"
    elif [ "$_tree_rc" -eq 2 ]; then
        _note_tree_compare_undetermined
    fi

    # mika#2503: refuse to open a PR whose whole content is pilot scratch — a
    # probe crate and its build artefacts, touching nothing the repo knows about.
    #
    # THE REFUSAL IS HERE, AFTER RECOVERY_CLASS IS COMPUTED, AND THAT PLACEMENT
    # IS THE FIX. Not setting RESCUED_DIRTY_WORKTREE=1 would NOT have been
    # enough: the rescue commit advances POST_RUN_HEAD, so
    # `PRE_RUN_HEAD != POST_RUN_HEAD` becomes true and the `commit-pushed-no-pr`
    # branch above opens the PR anyway. A fix placed at the flag site alone would
    # pass every local test and change NOTHING in production. Clearing
    # `_recovery_pr_due` covers all THREE classes by construction — which is also
    # the right perimeter, the predicate being about content and never about class.
    #
    # NOTHING IS DESTROYED BY THIS REFUSAL, and that is what makes it safe to put
    # on the nominal gate: the `wip()` commit is made, POST_RUN_HEAD is advanced,
    # `_push_branch` has already published the branch. Only the draft PR is
    # withheld, and the operator opens it with one command (named in RESULT).
    # Contrast the staging half in `.gitignore`, which is destructive in practice
    # and is therefore reserved to what is certainly regenerable — a cargo
    # `target/`.
    if [ "$_recovery_pr_due" = "1" ] && ! _rescue_touches_tracked_tree "$WORKTREE_DIR"; then
        _recovery_pr_due=0
        # The operator surface is RESULT — the callback body, which lands in
        # `tasks.result` — never a log line. Unit 2 runs at
        # `dispatch_claude_pilot` level, in the same regime as
        # `_check_pilot_force_push`: its stderr is `spawn_long_running_exec`'s
        # `Stdio::piped()` handle, which the executor reads ONLY inside
        # `if !status.success()`. On a dispatch that succeeds the pipe is dropped
        # unread — that is Signal M, and the mika#2050 class corrected three
        # times over on Signal S. So no grep is announced for this refusal; the
        # `echo` below is a convenience, deliberately NOT presented as a probe.
        echo "rescue_scratch_refused: content touches no tracked top-level directory — draft PR withheld (branch=$BRANCH, mika#2503)" >&2
        # The prose goes on its own lines, and the canonical status line through
        # `_set_pr_status_line` (mika#2121). Both halves are load-bearing: that
        # helper strips any prior `PR:`/`NO_PR:` so the delivered callback carries
        # EXACTLY ONE status line — site 2 in `_post_flight_recovery` has already
        # written one by the time we get here — and the reason must be a bare
        # snake_case token because the consumer is strict:
        # `dispatcher.rs::RE_NO_PR` is `(?m)^NO_PR:\s+([a-z_]+)`, declared class B
        # in `scripts/canonical-tokens.tsv`. Prose on that line would have had the
        # parser record the reason as the first lowercase word of the sentence.
        RESULT="${RESULT}
Draft PR withheld (mika#2503): the rescued content touches no top-level directory this repo tracks, so it is pilot scratch (a probe crate and/or its build artefacts) rather than an implementation.
Nothing was lost — the commit exists and branch ${BRANCH} is pushed.
To publish it anyway: gh pr create --repo senara-solutions/${REPO} --head ${BRANCH} --base main --draft"
        _set_pr_status_line "NO_PR: rescue_scratch_only"
    fi

    if [ "$_recovery_pr_due" = "1" ]; then
        # Recovery-class-specific PR title + unified body template (mika#1618)
        local _rescue_title
        local _rescue_class_fact
        if [ "$RECOVERY_CLASS" = "dirty-worktree" ]; then
            _rescue_title=$(_derive_recovery_pr_title "dirty-worktree" "$WORKTREE_DIR" "$REPO" "$ISSUE_NUM" "$LABELS" "$ISSUE_TITLE")
            _rescue_class_fact="The pilot session wrote file changes but never committed. dispatch-lib auto-committed with \`wip()\` prefix."
        elif [ "$RECOVERY_CLASS" = "no-shipping-tail" ]; then
            # mika#2492: the truth of this class, and it is not a wreck. The
            # title comes from the pilot's real head commit, exactly as for
            # commit-pushed-no-pr — both classes share the topology "the pilot
            # committed", they differ only on whether that was its whole job.
            _rescue_title=$(_derive_recovery_pr_title "no-shipping-tail" "$WORKTREE_DIR" "$REPO" "$ISSUE_NUM" "$LABELS" "$ISSUE_TITLE")
            _rescue_class_fact="The pilot ran under \`/ce-work <plan>\` (mika#1074 plan-on-branch override), whose perimeter is implementation and local verification only — without the shipping tail. It committed the plan's work and concluded; opening the PR is dispatch-lib's job (mika#1271), not a step it truncated before. This PR is draft because its review has not happened yet — never because its content is in doubt."
        else
            _rescue_title=$(_derive_recovery_pr_title "commit-pushed-no-pr" "$WORKTREE_DIR" "$REPO" "$ISSUE_NUM" "$LABELS" "$ISSUE_TITLE")
            _rescue_class_fact="The pilot session committed and pushed but did not open a PR (\`gh pr create\` failed, or the pilot ended its turn before invoking it — mika#1383). dispatch-lib opened this PR from the existing branch."
        fi

        # mika#1679 (Edit 2, mika-arch-ratified Option a, session 2d397bee): for
        # the commit-pushed-no-pr class, add an empty wip(mika#1383) marker commit
        # so the PR's head-commit headline matches Guard 2's `^wip\(` regex
        # (self-dev-webhook-qa `isDraft AND ^wip\(` conjunction). The pilot's own
        # head commit is a conventional `fix(/feat(` subject, so without this Guard
        # 2 would not fire — though Guard 1 (RECOVERY_PENDING marker) and qa-review
        # Step 1.5 (rescue header) still would. The PR *title* is already derived
        # above from the pilot's real head commit, so this marker does not change
        # the title — only the head-commit headline Guard 2 inspects. The
        # dirty-worktree class is already wip()-prefixed by its mika#1282 rescue
        # commit, so it is excluded here (no second empty commit).
        #
        # Idempotent (no marker stacking on re-dispatch): skip the commit when HEAD
        # is already a wip(mika#1383) marker, but still (re-)push so a marker from a
        # prior attempt whose push failed reaches origin. Push failure is surfaced,
        # not silently swallowed: `gh pr create` below opens the PR from the ORIGIN
        # branch, so an unpushed marker means the PR head won't match `^wip\(` and
        # Guard 2 won't arm. The rescue still proceeds — Guard 1 (RECOVERY_PENDING)
        # and qa-review Step 1.5 (rescue header) hold the draft regardless — but the
        # operator/telemetry must see that the Guard-2 belt is missing.
        if [ "$RECOVERY_CLASS" = "commit-pushed-no-pr" ]; then
            _marker_at_head=1
            # Le sujet de HEAD est capturé, puis LU en here-string : jamais
            # `printf … | grep -q` (mika#2055, mika#3130) — `grep -q` ferme le tube
            # au premier match, le producteur prend EPIPE, et sous le `pipefail`
            # que cette lib hérite de ses appelants le 141 ferait lire FAUX sur un
            # sujet PRÉSENT.
            _head_subject=$(git -C "$WORKTREE_DIR" log -1 --format='%s' 2>/dev/null || true)
            if grep -qF -- 'wip(mika#1383): auto-PR-create rescue' <<<"$_head_subject"; then
                echo "rescue_marker.skip_commit: head already a wip(mika#1383) marker (branch=$BRANCH)" >&2
            elif ! git -C "$WORKTREE_DIR" commit --allow-empty --no-verify -m "wip(mika#1383): auto-PR-create rescue for ${REPO}#${ISSUE_NUM}

The pilot committed and pushed but did not reach gh pr create before its turn
ended. dispatch-lib's mika#1396 rescue opened the draft PR. This empty marker
commit signals the rescue class so the qa-webhook wip-rescue draft guard fires.
The pilot's implementation work is in the commit(s) below this one." 2>&9; then
                _marker_at_head=0
                echo "rescue_marker.commit_failed: could not create wip(mika#1383) marker (branch=$BRANCH) — Guard 2 not armed; rescue proceeds on Guard 1 + qa-review Step 1.5" >&2
            fi
            if [ "$_marker_at_head" = "1" ] && ! git -C "$WORKTREE_DIR" push origin "$BRANCH" 2>&9; then
                echo "rescue_marker_push.failed: Guard 2 not armed — wip(mika#1383) marker did not reach origin (branch=$BRANCH); rescue proceeds on Guard 1 + qa-review Step 1.5" >&2
            fi
        fi

        # mika#2354: give `rescue-pipeline-verified` its producer. Measured
        # HERE — after the rescue commit and after the push, immediately before
        # `gh pr create` — so what is measured is the exact state this PR is
        # about to publish, not an earlier one.
        #
        # The clippy run below deliberately DUPLICATES the one `wip_rescue`
        # performs downstream. The two do not measure the same thing: this one
        # runs before the rebase onto main, that one after, and their
        # consequences differ (a marker on the body vs. an un-draft). Unifying
        # them would mean moving the measurement into a consumer, which AC7
        # refuses — the producer stays dispatch-lib, sole writer of its own
        # green light.
        local _rescue_verified="no" _rescue_verify_term="" _rescue_verify_excerpt=""
        local _rescue_compound=""
        if _rescue_verify_enabled; then
            local _rescue_verify_out=""
            # mika#2563: classified HERE as well as inside the measurement, and
            # that is forced by the shell rather than careless — the call below
            # runs in a `$(…)` SUBSHELL, so a global written by term 0 could not
            # reach the composer. Pure function of (`STATUS`, worktree state),
            # nothing between the two calls mutates either, so they cannot
            # disagree; the alternative — a second classification written out at
            # this site — is the duplicated-predicate class this file has had to
            # undo before (mika#2158).
            _rescue_compound=$(_rescue_compound_traversal "$WORKTREE_DIR")
            if _rescue_verify_out=$(_measure_pipeline_verified "$WORKTREE_DIR"); then
                _rescue_verified="yes"
            else
                _rescue_verify_term=$(head -1 <<<"$_rescue_verify_out")
                _rescue_verify_excerpt=$(tail -n +2 <<<"$_rescue_verify_out")
            fi
            # mika#2631 adds `rescue-committed=` and `trailing-committed=` (the
            # two stamps), so the two reasons a traversal
            # reads `not-applicable` are distinguishable: the session concluded
            # AND committed its own work, versus the rescue having committed for
            # it (which now measures instead).
            #
            # NOT A PROBE, and that is said rather than left to be discovered.
            # This runs at `dispatch_claude_pilot` level, so its stderr is
            # `spawn_long_running_exec`'s `Stdio::piped()` handle, which the
            # executor reads ONLY inside `if !status.success()`. On a dispatch
            # that succeeds the pipe is dropped unread — Signal M, the mika#2050
            # class corrected three times over on Signal S. The durable surface is
            # the PR body, which already carries BOTH halves of the attribution:
            # the `<!-- compound-traversal: … -->` marker and the class sentence
            # naming the auto-commit. Same refusal, same words, as mika#2503's own
            # `echo` a few hundred lines above: a convenience, deliberately not
            # presented as a probe.
            echo "rescue_pipeline_verified: verified=${_rescue_verified} term=${_rescue_verify_term:-none} compound-traversal=${_rescue_compound} rescue-committed=${RESCUED_DIRTY_WORKTREE:-unset} trailing-committed=${RESCUED_TRAILING_CONTENT:-unset} (mika#2354, mika#2563, mika#2631)" >&2
        else
            # The kill-switch leaves `$8` empty too, so the body stays
            # byte-identical to the pre-mika#2354 one — mika#2563 extends that
            # rollback rather than punching a hole in it.
            echo "rescue_pipeline_verified: disabled by MIKA_RESCUE_VERIFY_ENABLED — marker stays 'no', body unchanged (mika#2354)" >&2
        fi

        RESCUED_PR_URL=$(gh pr create \
            --repo "senara-solutions/$REPO" \
            --head "$BRANCH" \
            --base main \
            --draft \
            --title "$_rescue_title" \
            --body "$(_compose_rescue_pr_body "$WORKTREE_DIR" "$RECOVERY_CLASS" "$_rescue_class_fact" "$ISSUE_NUM" "$_rescue_verified" "$_rescue_verify_term" "$_rescue_verify_excerpt" "$_rescue_compound")" 2>&9 || true)

        if [ -n "$RESCUED_PR_URL" ]; then
            PR_URL="$RESCUED_PR_URL"
            # mika#2026: this PR was opened by dispatch-lib itself — the most
            # direct producer there is. Stamp origin on the artefact. Fail-open.
            _stamp_pr_origin "$REPO" "$RESCUED_PR_URL" loop || true
            # mika#1631: tag rescued PRs for staleness-probe targeting
            gh pr edit "$RESCUED_PR_URL" --add-label "wip-rescue" 2>&9 || true
            # mika#2121 (U1): the rescue opened a real PR, so drop the site-2
            # `NO_PR:` line first — the total-output contract allows exactly one
            # PR-status line, and `PR:` is now the true one.
            RESULT="$(printf '%s' "$RESULT" | sed '/^PR: /d; /^NO_PR: /d')"
            # mika#1352: emit canonical `PR:` line alongside the descriptive
            # `Draft PR (dispatch-lib recovery):` line. mika-dev's callback
            # parser (dispatcher.rs) matches line-anchored `^PR: ` —
            # without this, claude_pilot.pr_url is never written and the
            # parent task false-fails as `callback_delivered_without_pr_url`
            # despite the rescued PR being open and reviewable. See mika#871
            # R4 for the canonical contract.
            if [ "$RECOVERY_CLASS" = "no-shipping-tail" ]; then
                # mika#2492: the nominal path. No `RECOVERY_PENDING: true` —
                # that marker is what makes self-dev-callback write
                # `unpushed_recovery_pending` into tasks.metadata, which makes
                # the qa-webhook Guard 1 skip the autonomous review and escalate
                # to the operator. A pilot that did exactly what its perimeter
                # asked has nothing pending.
                RESULT="${RESULT}
Draft PR (opened by dispatch-lib): ${PR_URL}
PR: ${PR_URL}"
                # The `Outcome:` posed inside _post_flight_recovery named this
                # very window ("did not reach PR creation"); it is now false, and
                # the sister of _set_pr_status_line replaces it in one line so
                # the one-Outcome-line contract holds by construction.
                _set_outcome_line "Outcome: PR_OPENED — ${PR_URL}"
            else
                RESULT="${RESULT}
Draft PR (dispatch-lib recovery): ${PR_URL}
PR: ${PR_URL}
RECOVERY_PENDING: true"
            fi
            # mika#1613: structured marker parsed by self-dev-callback, which
            # writes `unpushed_recovery_pending: true` into tasks.metadata. That
            # flag makes the qa-webhook recovery-skip guard fire so this rescue
            # draft PR is NOT autonomously un-drafted + auto-merged. Both recovery
            # classes (dirty-worktree mika#1282, commit-pushed-no-pr mika#1396)
            # flow through this block, so a single marker covers both. Guarded by
            # `if [ -n "$RESCUED_PR_URL" ]` — only emitted when a rescue PR opened.
        else
            # mika#2121 (U1): the rescue `gh pr create` failed (empty
            # RESCUED_PR_URL). Its silence means "the rescue PR could not be
            # created", NOT "no PR on the branch" — a fifth reason distinct from
            # the site-1/2 `gh pr list` set (KTD2). Name it so the reaper writes
            # `callback_no_pr_rescue_pr_create_failed` instead of the generic
            # motif. This supersedes the `NO_PR: no_pr_on_branch` site 2 emitted.
            # The gh stderr already went to the trace fd (2>&9), so it is not
            # swallowed.
            #
            # mika#2151 (the third silence): `gh pr create` fails with "a pull
            # request for branch … already exists" whenever the rescue landed on
            # a branch that already carries an open PR. That failure IS the proof
            # the rescued content entered a PR someone may already have reviewed,
            # and spending it on the generic create-failed motif throws the proof
            # away — misreporting "no PR" for a dispatch that demonstrably has
            # one. Ask which of the two it was, and report accordingly.
            local _existing_pr
            _existing_pr=$(_pr_list_url "$REPO" "$BRANCH")
            if [ -n "$_existing_pr" ]; then
                echo "rescue_pr_create.pr_already_open: branch=${BRANCH} pr=${_existing_pr} — the rescued content entered a PR opened before this dispatch" >&2
                PR_URL="$_existing_pr"
                _set_pr_status_line "PR: ${_existing_pr}"
                RESULT="${RESULT}
Rescue-into-open-PR (mika#2151): no rescue PR was opened because ${_existing_pr} was already open on ${BRANCH}. The rescued commits went into THAT PR — see the notice posted on it."
                # Deliberately no `RECOVERY_PENDING: true` here. That marker
                # holds back a draft PR dispatch-lib itself opened; this PR is
                # someone else's, already in the normal review flow. The brakes
                # for this case are mika#2151's comment, label and dismissal.
            else
                _set_pr_status_line "NO_PR: rescue_pr_create_failed"
            fi
        fi
    fi

    _deliver_callback
}
