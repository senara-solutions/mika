INSTALL_DIR ?= $(HOME)/.local/bin
BINARIES := mika mika-spirit mika-gateway

.PHONY: build build-dashboard deploy stop restart install install-permission-policy-plugin test-permission-policy-plugin test test-async-db-saturation test-dispatch-lib test-find-issue-plan measure-plan-header-coverage test-handler-crash-step test-measure-webhook-turn-cost test-measure-mika-subcommand-cost test-pr-origin test-rescue-signal test-rescue-closes-guard test-rescue-pipeline-verified test-rescue-tree-equals-main test-pilot-halt-declared test-rescue-cause-token test-lean-tail-regression test-dispatch-symmetry test-pilot-egress-proxy test-sandbox-secret-argv test-pilot-phase2b-argv test-pilot-orientation-block test-demote-pipeline-failure test-github-token-not-in-sandbox test-sandbox-git-usable test-sandbox-gh-usable test-egress-sentinel-staging test-egress-sentinel-enforcement test-egress-push-bound test-egress-push-scope-staging test-egress-relay-socket-env test-shared-checkout-guard check-cta-primitives test-pilot-push-guard test-cwd-guard test-python-installer-guard test-issue-annotation-guard verify-no-secret-in-setenv verify-no-sigpipe-grep check-byte-slices check-substrate-leak check-image-tags-immutable check-pilot-instruction-paths check-dispatch-seats-declared check-pilot-turn-ceiling-labels check-root-files check-release-debuginfo check-release-tag check-install-major-gate check-suite-wiring test-verify-npm-publish verify-egress-no-log verify-egress-manifest verify-bundled-skills lint fmt check check-webhook-chain check-ngrok test-smoke-webhook-chain deploy-info clean help calibrate-mika-dev calibrate-mika-arch calibrate-mika-qa calibrate-mika-orchestrator

help: ## Show this help
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | sort | awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-20s\033[0m %s\n", $$1, $$2}'

build: ## Build release binaries with telemetry
	cargo build --release --features telemetry

build-debug: ## Build debug binaries
	cargo build

build-dashboard: ## Build dashboard for production (installs deps + builds shared UI lib)
	npm ci
	npm run build -w packages/ui
	npm run build --prefix dashboard

stop: ## Stop running mika-spirit and mika-gateway (via OpenRC)
	@for bin in mika-spirit mika-gateway; do \
		echo "Stopping $$bin..."; \
		sudo rc-service "$$bin" stop || true; \
	done

restart: ## Restart mika-spirit and mika-gateway (via OpenRC)
	@for bin in mika-spirit mika-gateway; do \
		echo "Restarting $$bin..."; \
		sudo rc-service "$$bin" restart || true; \
	done

install: ## Copy release binaries + scripts to INSTALL_DIR (safe while services run)
	@mkdir -p $(INSTALL_DIR)
	@for bin in $(BINARIES); do \
		if [ ! -f target/release/$$bin ]; then \
			echo "ERROR: target/release/$$bin not found. Run 'make build' first." >&2; \
			exit 1; \
		fi; \
		cp target/release/$$bin $(INSTALL_DIR)/$$bin.tmp; \
		mv $(INSTALL_DIR)/$$bin.tmp $(INSTALL_DIR)/$$bin; \
		if [ "$$(uname)" = "Darwin" ]; then codesign -s - $(INSTALL_DIR)/$$bin; fi; \
		echo "Installed $$bin -> $(INSTALL_DIR)/$$bin"; \
	done
	@# Ship the pilot egress proxy alongside the binaries so dispatch-lib.sh
	@# can find it on PATH (bwrap Phase 2b — network cut + hostname allowlist).
	@cp scripts/mika-pilot-egress-proxy $(INSTALL_DIR)/mika-pilot-egress-proxy.tmp
	@chmod +x $(INSTALL_DIR)/mika-pilot-egress-proxy.tmp
	@mv $(INSTALL_DIR)/mika-pilot-egress-proxy.tmp $(INSTALL_DIR)/mika-pilot-egress-proxy
	@echo "Installed mika-pilot-egress-proxy -> $(INSTALL_DIR)/mika-pilot-egress-proxy"
	@# addon deployed at stable path (2026-08-05).
	@cp scripts/mika-pilot-anthropic-auth-addon.py $(INSTALL_DIR)/mika-pilot-anthropic-auth-addon.py.tmp
	@mv $(INSTALL_DIR)/mika-pilot-anthropic-auth-addon.py.tmp $(INSTALL_DIR)/mika-pilot-anthropic-auth-addon.py
	@echo "Installed mika-pilot-anthropic-auth-addon.py"
	@# github auth-injection addon — host-side GitHub token injection (mika#2056).
	@cp scripts/mika-pilot-github-auth-addon.py $(INSTALL_DIR)/mika-pilot-github-auth-addon.py.tmp
	@mv $(INSTALL_DIR)/mika-pilot-github-auth-addon.py.tmp $(INSTALL_DIR)/mika-pilot-github-auth-addon.py
	@echo "Installed mika-pilot-github-auth-addon.py"

deploy: deploy-info build-dashboard build install restart check-webhook-chain ## Full deploy: build, install, restart

install-permission-policy-plugin: ## Install mika-permission-policy plugin into claude-pilot's uv tool env (mika#1817)
	@# The plugin lives in tools/mika_permission_policy/ and provides the
	@# per-binary safety functions loaded by claude-pilot's per-spawn evaluator
	@# when MIKA_PERMISSION_POLICY_MODE=per_spawn +
	@# MIKA_PERMISSION_POLICY_MODULE=mika_permission_policy:get_policy are set.
	@#
	@# `--with-editable` injects the plugin into the same uv tool env as
	@# claude-pilot so the running interpreter can `import mika_permission_policy`.
	@# `--reinstall --force` matches the discipline in the meta-repo
	@# CLAUDE.md deploy target for claude-pilot itself.
	uv tool install --reinstall --force --editable ../claude-pilot \
		--with-editable ./tools/mika_permission_policy

test-permission-policy-plugin: ## Run the permission-policy plugin test suite (mika#1817)
	cd tools/mika_permission_policy && uv sync --all-extras --quiet && uv run pytest -q

check-webhook-chain: ## Verify the inbound webhook chain by traversing it (never fatal, mika#2135)
	@# The probe owns every message it emits, so there is exactly one place where
	@# the wording of a substrate warning is written. It stays silent on a live
	@# chain (mika#2135 AC3), prints a WARNING on a broken one, and prints a NOTE
	@# — never a warning — when it could verify nothing (no declared URL, no
	@# network). That NOTE/WARNING split is what reconciles AC3's "ends without a
	@# warning" with mika#2205's "a silently inert check reads exactly like an idle
	@# one"; `deploy-info` below already prints a bare NOTE for the same reason.
	@#
	@# Never fatal, whatever the verdict: the deploy chain is fail-open, and a
	@# deploy blocked by a network probe would be an operational regression. This
	@# posture is inherited from the target this replaced.
	@bash scripts/smoke-webhook-chain || true

# Transition alias — 2026-09-20, mika#2135.
# The meta-repo `mika-platform` Makefile calls `make -C mika check-ngrok` by name
# rather than delegating to `make -C mika deploy`. Renaming without this alias
# would break `make deploy` over there with "No rule to make target 'check-ngrok'"
# — a regression worse than the defect being repaired. The alias carries no logic
# and emits nothing of its own, so no message names ngrok anywhere (AC2 is about
# the message, not the target name). Follow-up ticket on `mika-platform`: switch
# the caller to `check-webhook-chain`, then delete these three lines.
check-ngrok: check-webhook-chain

deploy-info: ## Print built SHA and warn if local HEAD is behind origin/main
	@BRANCH=$$(git rev-parse --abbrev-ref HEAD); \
	if [ "$$BRANCH" != "main" ]; then \
	  if [ "$${FORCE_DEPLOY_FROM_BRANCH:-}" = "1" ]; then \
	    printf "\033[1;33mWARN: deploying from '%s' (FORCE_DEPLOY_FROM_BRANCH=1)\033[0m\n" "$$BRANCH" >&2; \
	  else \
	    printf "\033[1;31mABORT: on '%s', not main.\033[0m\n" "$$BRANCH" >&2; \
	    echo "  Fix:      git checkout main && git pull --ff-only" >&2; \
	    echo "  Override: FORCE_DEPLOY_FROM_BRANCH=1 make deploy" >&2; \
	    echo "  Canonical: cd ../mika-platform && make deploy" >&2; \
	    exit 1; \
	  fi; \
	fi
	@echo "Building from: $$(git rev-parse --abbrev-ref HEAD) @ $$(git rev-parse --short HEAD) ($$(git log -1 --pretty=format:'%s'))"
	@if git fetch -q origin main 2>/dev/null; then \
	  AHEAD=$$(git rev-list --count HEAD..origin/main 2>/dev/null || echo 0); \
	  if [ "$$AHEAD" -gt 0 ]; then \
	    echo "WARNING: HEAD is $$AHEAD commits behind origin/main. Run 'git pull --ff-only' if you intended to deploy origin/main."; \
	  else \
	    echo "origin/main: up to date"; \
	  fi; \
	else \
	  echo "NOTE: could not reach origin (network/auth) — skipping freshness check."; \
	fi

calibrate-mika-dev: ## Pre-swap calibration gate for mika-dev (MODEL=provider/model required)
	@if [ -z "$(MODEL)" ]; then echo "Error: MODEL is required. Example: make calibrate-mika-dev MODEL=anthropic/claude-sonnet-4-6" >&2; exit 1; fi
	cargo run --bin calibrate --release -- --role mika-dev --model "$(MODEL)" --baseline docs/eval/calibration/baselines/latest.json

calibrate-mika-arch: ## Pre-swap calibration gate for mika-arch (MODEL=provider/model required)
	@if [ -z "$(MODEL)" ]; then echo "Error: MODEL is required. Example: make calibrate-mika-arch MODEL=anthropic/claude-sonnet-4-6" >&2; exit 1; fi
	cargo run --bin calibrate --release -- --role mika-arch --model "$(MODEL)" --baseline docs/eval/calibration/baselines/latest.json

calibrate-mika-qa: ## Pre-swap calibration gate for mika-qa (MODEL=provider/model required)
	@if [ -z "$(MODEL)" ]; then echo "Error: MODEL is required. Example: make calibrate-mika-qa MODEL=anthropic/claude-sonnet-4-6" >&2; exit 1; fi
	cargo run --bin calibrate --release -- --role mika-qa --model "$(MODEL)" --baseline docs/eval/calibration/baselines/latest.json

calibrate-mika-orchestrator: ## Pre-swap calibration gate for mika-orchestrator (MODEL=provider/model required)
	@if [ -z "$(MODEL)" ]; then echo "Error: MODEL is required. Example: make calibrate-mika-orchestrator MODEL=anthropic/claude-sonnet-4-6" >&2; exit 1; fi
	cargo run --bin calibrate --release -- --role mika-orchestrator --model "$(MODEL)" --baseline docs/eval/calibration/baselines/latest.json

test: ## Run all tests
	cargo test
	@bash skills/bundled/_shared/test-dispatch-lib.sh
	@bash skills/bundled/_shared/tests/test_dev_groom_dirty_rescue.sh
	@bash skills/bundled/_shared/tests/test_find_issue_plan.sh
	@bash skills/bundled/_shared/tests/test_callout_plan_identity_3174.sh
	@bash skills/bundled/_shared/tests/test_stamp_pr_origin.sh
	@bash skills/bundled/_shared/tests/test_stamp_issue_seat.sh
	@bash skills/bundled/_shared/tests/test_rescue_signal_open_pr.sh
	# mika#3178 vol 2/7 — les cinq premières familles scindées de l'agrégat.
	# Câblées DIRECTEMENT dans les deux cibles : `check-suite-wiring.sh` ne voit
	# pas un appel fait depuis le corps d'une autre suite (mika#2761).
	@bash skills/bundled/_shared/tests/test_dispatch_lib_iterate_1271.sh
	@bash skills/bundled/_shared/tests/test_dispatch_lib_escalate_1271.sh
	@bash skills/bundled/_shared/tests/test_dispatch_lib_groom_gate_2811.sh
	@bash skills/bundled/_shared/tests/test_dispatch_lib_push_divergence_1364.sh
	@bash skills/bundled/_shared/tests/test_dispatch_lib_preflight_1472.sh
	# mika#3178 vol 3/7 — familles 6 à 10. Même raison de câblage direct que
	# ci-dessus : `check-suite-wiring.sh` ne voit pas un appel fait depuis le
	# corps d'une autre suite (mika#2761).
	@bash skills/bundled/_shared/tests/test_dispatch_lib_groom_callback_1772.sh
	@bash skills/bundled/_shared/tests/test_dispatch_lib_gate_arms_3118.sh
	@bash skills/bundled/_shared/tests/test_dispatch_lib_output_gate_1996.sh
	@bash skills/bundled/_shared/tests/test_dispatch_lib_pr_state_2121.sh
	@bash skills/bundled/_shared/tests/test_dispatch_lib_plan_callout_2120.sh
	# mika#3178 vol 4/7 — familles 11 à 15. Câblage direct, même raison qu'aux
	# vols 2 et 3 : `check-suite-wiring.sh` ne voit pas un appel fait depuis le
	# corps d'une autre suite (mika#2761).
	@bash skills/bundled/_shared/tests/test_dispatch_lib_arch_passes.sh
	@bash skills/bundled/_shared/tests/test_dispatch_lib_worktree_removal_1943.sh
	@bash skills/bundled/_shared/tests/test_dispatch_lib_fire_disposition.sh
	@bash skills/bundled/_shared/tests/test_dispatch_lib_halt_notes.sh
	@bash skills/bundled/_shared/tests/test_dispatch_lib_marker_position_2590.sh
	# mika#3178 vol 5/7 — familles 16 à 18 et 20. Câblage direct, même raison
	# qu'aux vols 2 à 4 : `check-suite-wiring.sh` ne voit pas un appel fait
	# depuis le corps d'une autre suite (mika#2761). La famille 19 est reportée
	# au vol 6 — son scan X1 lit `$$0` et y cherche une fenêtre de la famille 21,
	# que seul un fichier portant les deux peut satisfaire.
	@bash skills/bundled/_shared/tests/test_dispatch_lib_token_parity_2608.sh
	@bash skills/bundled/_shared/tests/test_dispatch_lib_push_remote_2626.sh
	@bash skills/bundled/_shared/tests/test_dispatch_lib_plan_size_gate_2636.sh
	@bash skills/bundled/_shared/tests/test_dispatch_lib_arch_disposition_2641.sh
	# mika#3178 vol 6/7 — familles 19 et 21 à 25, le dernier vol d'extraction.
	# Câblage direct, même raison qu'aux vols 2 à 5 : `check-suite-wiring.sh` ne
	# voit pas un appel fait depuis le corps d'une autre suite (mika#2761). La
	# première suite porte DEUX familles, la 19 et la 21 : le scan X1 de la 19
	# lit `$$0` et y cherche une fenêtre qui vit dans la 21.
	@bash skills/bundled/_shared/tests/test_dispatch_lib_plan_size_flight_2693_2701.sh
	@bash skills/bundled/_shared/tests/test_dispatch_lib_revise_termination_2077.sh
	@bash skills/bundled/_shared/tests/test_dispatch_lib_branch_resume_2976.sh
	@bash skills/bundled/_shared/tests/test_dispatch_lib_unparsed_retry_2996.sh
	@bash skills/bundled/_shared/tests/test_dispatch_lib_launch_gate_3121.sh
	@bash skills/bundled/_shared/tests/test_dispatch_lib_groom_inherited_plan_3188.sh
	@bash skills/bundled/_shared/tests/test_rescue_closes_guard.sh
	@bash skills/bundled/_shared/tests/test_rescue_pipeline_verified.sh
	@bash skills/bundled/_shared/tests/test_handler_crash_step.sh
	@bash skills/bundled/_shared/tests/test_pr_push_guard.sh
	@bash scripts/check-pilot-push-sites.sh
	@bash scripts/test-check-pilot-push-sites.sh
	@bash scripts/test-pr-origin-report.sh
	@bash skills/bundled/_shared/tests/test_sandbox_no_secret_in_argv.sh
	@bash skills/bundled/_shared/tests/test_pilot_phase2b_argv.sh
	@bash skills/bundled/_shared/tests/test_demote_pipeline_failure.sh
	@bash skills/bundled/_shared/tests/test-pilot-github-token-not-in-sandbox.sh
	@bash skills/bundled/_shared/tests/test_sandbox_git_usable.sh
	@bash skills/bundled/_shared/tests/test_sandbox_gh_usable.sh
	@bash skills/bundled/_shared/tests/test_egress_sentinel_staging.sh
	@bash skills/bundled/_shared/tests/test_egress_sentinel_enforcement.sh
	@bash skills/bundled/_shared/tests/test_egress_push_bound.sh
	@bash skills/bundled/_shared/tests/test_egress_push_scope_staging.sh
	@bash skills/bundled/_shared/tests/test_egress_relay_socket_and_env.sh
	@bash skills/bundled/_shared/tests/test_sandbox_log_dir_bound.sh
	@bash scripts/verify-no-secret-in-setenv.sh
	@bash scripts/test-verify-no-secret-in-setenv.sh
	@bash scripts/verify-egress-no-log.sh
	@bash scripts/test-verify-egress-no-log.sh
	@bash scripts/test-audit-egress-no-log.sh
	@bash scripts/verify-egress-manifest.sh
	@bash scripts/test-verify-egress-manifest.sh
	@bash scripts/test-dispatch-symmetry.sh
	@bash scripts/deploy-info-test.sh
	@bash scripts/test-smoke-webhook-chain.sh
	@bash scripts/verify-no-sigpipe-grep.sh
	@bash scripts/test-verify-no-sigpipe-grep.sh
	@bash scripts/check-image-tags-immutable.sh
	@bash scripts/test-check-image-tags-immutable.sh
	@bash scripts/check-dispatch-seats-declared.sh
	@bash scripts/test-check-dispatch-seats-declared.sh
	@bash scripts/check-pilot-turn-ceiling-labels.sh
	@bash scripts/test-check-pilot-turn-ceiling-labels.sh
	@bash scripts/check-root-files.sh
	@bash scripts/test-check-root-files.sh
	# mika#3179 — `skills/bundled/_shared/test-dispatch-lib.sh` est GELÉ : le lint
	# refuse toute croissance et dit où placer le prochain bloc (#3178 pour la
	# scission). Les deux lignes sont aussi dans `test-dispatch-lib`, la cible
	# que la CI nomme — ici seul, le lint ne serait pas une porte de merge.
	@bash scripts/check-dispatch-lib-aggregate-frozen.sh
	@bash scripts/test-check-dispatch-lib-aggregate-frozen.sh
	@bash scripts/check-issue-comment-patch-guard.sh
	@bash scripts/test-annotate-issue-token-comment.sh
	@bash scripts/check-pilot-instruction-paths.sh
	@bash scripts/test-check-pilot-instruction-paths.sh
	@python3 -B scripts/test-pilot-egress-proxy-status.py
	@python3 -B scripts/test-pilot-egress-keepalive.py

test-async-db-saturation: ## Run async DB channel saturation regression test (mika#1258)
	cargo test -p mika-agent --lib -- async_db::tests::test_async_db_saturated_channel_does_not_pin_workers --nocapture

test-dispatch-lib: ## Run the dispatch-lib assertion suites (mika#1772 wired it into CI)
	@bash skills/bundled/_shared/test-dispatch-lib.sh
	@bash skills/bundled/_shared/tests/test_dev_groom_dirty_rescue.sh
	@bash skills/bundled/_shared/tests/test_lean_tail_regression.sh
	# mika#3174 — la suite vit dans `tests/` et PAS dans l'agrégat ci-dessus :
	# `test-dispatch-lib.sh` frôle le plafond `LARGE_FILE_LIMIT` de
	# `scripts/check-secrets.sh`, et y ajouter le bloc faisait rougir `Secret Scan`
	# sur une taille. Elle est donc câblée ICI, dans la cible que la CI appelle.
	@bash skills/bundled/_shared/tests/test_callout_plan_identity_3174.sh
	# mika#3178 vol 2/7 — familles 1 à 5. L'agrégat garde ses deux appels : il
	# n'est retiré qu'au vol 7, donc les mêmes blocs tournent deux fois jusque-là.
	@bash skills/bundled/_shared/tests/test_dispatch_lib_iterate_1271.sh
	@bash skills/bundled/_shared/tests/test_dispatch_lib_escalate_1271.sh
	@bash skills/bundled/_shared/tests/test_dispatch_lib_groom_gate_2811.sh
	@bash skills/bundled/_shared/tests/test_dispatch_lib_push_divergence_1364.sh
	@bash skills/bundled/_shared/tests/test_dispatch_lib_preflight_1472.sh
	# mika#3178 vol 3/7 — familles 6 à 10. L'agrégat garde ses deux appels
	# jusqu'au vol 7, donc les mêmes blocs tournent deux fois jusque-là.
	@bash skills/bundled/_shared/tests/test_dispatch_lib_groom_callback_1772.sh
	@bash skills/bundled/_shared/tests/test_dispatch_lib_gate_arms_3118.sh
	@bash skills/bundled/_shared/tests/test_dispatch_lib_output_gate_1996.sh
	@bash skills/bundled/_shared/tests/test_dispatch_lib_pr_state_2121.sh
	@bash skills/bundled/_shared/tests/test_dispatch_lib_plan_callout_2120.sh
	# mika#3178 vol 4/7 — familles 11 à 15. L'agrégat garde ses deux appels
	# jusqu'au vol 7, donc les mêmes blocs tournent deux fois jusque-là.
	@bash skills/bundled/_shared/tests/test_dispatch_lib_arch_passes.sh
	@bash skills/bundled/_shared/tests/test_dispatch_lib_worktree_removal_1943.sh
	@bash skills/bundled/_shared/tests/test_dispatch_lib_fire_disposition.sh
	@bash skills/bundled/_shared/tests/test_dispatch_lib_halt_notes.sh
	@bash skills/bundled/_shared/tests/test_dispatch_lib_marker_position_2590.sh
	# mika#3178 vol 5/7 — familles 16 à 18 et 20. L'agrégat garde ses deux
	# appels jusqu'au vol 7, donc les mêmes blocs tournent deux fois jusque-là.
	# La famille 19 est reportée au vol 6 ; l'agrégat la porte encore.
	@bash skills/bundled/_shared/tests/test_dispatch_lib_token_parity_2608.sh
	@bash skills/bundled/_shared/tests/test_dispatch_lib_push_remote_2626.sh
	@bash skills/bundled/_shared/tests/test_dispatch_lib_plan_size_gate_2636.sh
	@bash skills/bundled/_shared/tests/test_dispatch_lib_arch_disposition_2641.sh
	# mika#3178 vol 6/7 — familles 19 et 21 à 25, le dernier vol d'extraction.
	# L'agrégat garde ses deux appels jusqu'au vol 7, donc les mêmes blocs
	# tournent deux fois jusque-là. La première suite porte DEUX familles, la 19
	# et la 21 : le scan X1 de la 19 lit `$$0` et y cherche une fenêtre de la 21.
	@bash skills/bundled/_shared/tests/test_dispatch_lib_plan_size_flight_2693_2701.sh
	@bash skills/bundled/_shared/tests/test_dispatch_lib_revise_termination_2077.sh
	@bash skills/bundled/_shared/tests/test_dispatch_lib_branch_resume_2976.sh
	@bash skills/bundled/_shared/tests/test_dispatch_lib_unparsed_retry_2996.sh
	@bash skills/bundled/_shared/tests/test_dispatch_lib_launch_gate_3121.sh
	# mika#3188 vol 2/2 — le post-vol et la boucle de groom sur un plan hérité
	# de `main`. Câblage direct, aucune entrée dans `scripts/suite-wiring.tsv` :
	# la comparaison du lint est bidirectionnelle, et une entrée pour une suite
	# que la CI atteint échoue.
	@bash skills/bundled/_shared/tests/test_dispatch_lib_groom_inherited_plan_3188.sh
	# mika#3179 — et le gel qui rend la règle ci-dessus opposable AVANT la CI :
	# le lint refuse toute croissance de l'agrégat et nomme le geste (une suite
	# neuve sous `tests/`) plutôt que l'allowlist que `Secret Scan` suggère.
	# Son harnais mesure que la constante n'a pas dérivé. Scission : #3178.
	@bash scripts/check-dispatch-lib-aggregate-frozen.sh
	@bash scripts/test-check-dispatch-lib-aggregate-frozen.sh

test-find-issue-plan: ## Run the plan-discovery suite (mika#2038 wired it into CI)
	@bash skills/bundled/_shared/tests/test_find_issue_plan.sh

measure-plan-header-coverage: ## Report which plan headers the mika#2038 refutation reader actually reads (mika#2606 — instrument, deliberately NOT a CI gate)
	@bash scripts/measure-plan-header-coverage.sh $(GLOB)

test-measure-empty-turns: ## Pin the axis-B emptiness predicate and its four negative controls (mika#1910)
	@bash scripts/test-measure-empty-turns.sh

test-measure-webhook-turn-cost: ## Pin the webhook-turn register reader: the turn is a SUM, the release term, the crossing of the two taxonomies, the outcome joined by request_id — 4 positive + 16 negative controls (mika#2680, mika#2855)
	@bash scripts/test-measure-webhook-turn-cost.sh

test-measure-mika-subcommand-cost: ## Pin the S3 probe: both threshold polarities, the derived site count, the empty-population refusal — 6 controls, no real `mika` (mika#2194)
	@bash scripts/test-measure-mika-subcommand-cost.sh

test-rescue-signal: ## Run the rescue-into-open-PR signal suite (mika#2151)
	@bash skills/bundled/_shared/tests/test_rescue_signal_open_pr.sh

test-rescue-closes-guard: ## Verify the rescue net only writes `Closes #N` when it carries work (mika#2157)
	@bash skills/bundled/_shared/tests/test_rescue_closes_guard.sh

test-rescue-pipeline-verified: ## Verify the `rescue-pipeline-verified` marker is measured, fail-closed, kill-switchable (mika#2354)
	@bash skills/bundled/_shared/tests/test_rescue_pipeline_verified.sh

# mika#3038 — ce target lance la suite SEULE. Sa porte de merge est l'étape
# nommée du job `dispatch-lib-offline-suites` de ci.yml, pas ce target : un
# target qu'aucun workflow ne nomme ne refuse rien (mika#2578).
test-rescue-tree-equals-main: ## Verify no rescue draft opens on a head whose tree is already origin/main's (mika#3038)
	@bash skills/bundled/_shared/tests/test_rescue_tree_equals_main.sh

# mika#3142 — ce target lance la suite SEULE. Sa porte de merge est l'étape
# nommée du job `dispatch-lib-offline-suites` de ci.yml, pas ce target : un
# target qu'aucun workflow ne nomme ne refuse rien (mika#2578).
test-pilot-halt-declared: ## Verify a pilot-declared halt is read from the session log's tail, and the rule's quotation is not (mika#3142)
	@bash skills/bundled/_shared/tests/test_pilot_halt_declared.sh

# mika#3118 — ce target lance la suite SEULE. Sa porte de merge est l'étape
# nommée du job `dispatch-lib-offline-suites` de ci.yml, pas ce target : un
# target qu'aucun workflow ne nomme ne refuse rien (mika#2578).
test-plan-halt-declared: ## Verify a plan declaring its own halt does not come out of grooming as a green light (mika#3118)
	@bash skills/bundled/_shared/tests/test_plan_halt_declared.sh

test-handler-crash-step: ## Verify a long-running handler names the step it crashed on, and arms its trap first (mika#2532)
	@bash skills/bundled/_shared/tests/test_handler_crash_step.sh

test-rescue-cause-token: ## Verify the rescue commit subject names its cause, derived from _halt_family (mika#2539)
	@bash skills/bundled/_shared/tests/test_rescue_cause_token.sh
	@bash skills/bundled/_shared/tests/test_rescue_commit_no_verify.sh

# mika#2729 — ce target existe pour lancer la suite SEULE. Sa porte de merge,
# elle, est la ligne ajoutée à `test-dispatch-lib` ci-dessus : ce que la suite
# atteste vit dans `dispatch-lib.sh`, donc elle appartient à l'agrégat que le job
# `Check` exécute déjà, et aucun nouveau step de `ci.yml` n'est dû.
test-lean-tail-regression: ## Attest the lean-tail invocation detector — positive control, negative controls, mutation probes (mika#2729)
	@bash skills/bundled/_shared/tests/test_lean_tail_regression.sh

test-pilot-push-guard: ## Pin the PR-branch push guard and refuse unguarded push sites in skill handlers (mika#2520)
	@bash skills/bundled/_shared/tests/test_pr_push_guard.sh
	@bash scripts/check-pilot-push-sites.sh
	@bash scripts/test-check-pilot-push-sites.sh

test-pr-origin: ## Run the PR-origin marker + report suites (mika#2026)
	@bash skills/bundled/_shared/tests/test_stamp_pr_origin.sh
	@bash scripts/test-pr-origin-report.sh

test-stamp-issue-seat: ## Verify dispatch-lib claims the issue with dispatch:loop and releases it on exit (mika#2155)
	@bash skills/bundled/_shared/tests/test_stamp_issue_seat.sh

test-sandbox-secret-argv: ## Verify no credential value reaches the pilot sandbox argv or trace (mika#2039 R8)
	@bash skills/bundled/_shared/tests/test_sandbox_no_secret_in_argv.sh

test-pilot-phase2b-argv: ## Verify the Phase 2b entrypoint passes the pilot argv as positional parameters (mika#2077)
	@bash skills/bundled/_shared/tests/test_pilot_phase2b_argv.sh

test-pilot-orientation-block: ## Verify the pilot is situated BEFORE it reads the ticket's host paths (mika#2108)
	@bash skills/bundled/_shared/tests/test_pilot_orientation_block.sh

test-demote-pipeline-failure: ## Verify a stale PIPELINE FAILURE block is demoted, never decapitated (mika#2077)
	@bash skills/bundled/_shared/tests/test_demote_pipeline_failure.sh

test-github-token-not-in-sandbox: ## Verify the GitHub token is host-reachable but sandbox-absent (mika#2056)
	@bash skills/bundled/_shared/tests/test-pilot-github-token-not-in-sandbox.sh

test-sandbox-git-usable: ## Verify git works inside the pilot sandbox and containment stays closed (mika#2141)
	@bash skills/bundled/_shared/tests/test_sandbox_git_usable.sh

test-sandbox-gh-usable: ## Verify gh leaves for the network inside the pilot sandbox, and stops on gh auth login without the placeholder (mika#2572)
	@bash skills/bundled/_shared/tests/test_sandbox_gh_usable.sh

test-egress-sentinel-staging: ## Verify the per-spawn egress sentinel is drawn, attested host-side, and that the argv value is the one the registry attests — operator switch and fail-open included (mika#2716)
	@bash skills/bundled/_shared/tests/test_egress_sentinel_staging.sh

test-egress-sentinel-enforcement: ## Verify the addon REQUIRES the egress sentinel on api.github.com — three refusal reasons, a DENY log that never discloses, TTL purge, github.com untouched, and the operator rollback honoured addon-side (mika#2724)
	@bash skills/bundled/_shared/tests/test_egress_sentinel_enforcement.sh

test-egress-push-bound: ## Verify the addon BOUNDS a git-receive-pack on github.com — seven refusal reasons, the declared perimeter's repository AND branch dimensions, the 4-byte auth probe and the chunked push still passing, the fetch untouched, and the dedicated rollback honoured (mika#2736, mika#2751, mika#2776)
	@bash skills/bundled/_shared/tests/test_egress_push_bound.sh

test-egress-push-scope-staging: ## Verify the launcher DECLARES the spawn's push perimeter host-side — repository AND branch coupled in one 0600 entry per spawn under a 0700 registry, the shape the addon reads, no reader of the switch, fail-open and call-time path included (mika#2751, mika#2776)
	@bash skills/bundled/_shared/tests/test_egress_push_scope_staging.sh

test-egress-relay-socket-env: ## Verify the egress relay socket is 0600, reachable from a bwrap pilot, and that the relay starts from a minimal environment — negative control included
	@bash skills/bundled/_shared/tests/test_egress_relay_socket_and_env.sh

test-cwd-guard: ## Pin the four named cwd refusals, their ORDER, and the handler wiring — pre-fix negative control included (mika#2536)
	@bash scripts/test-cwd-guard.sh

test-python-installer-guard: ## Pin the run_shell refusal of host-Python installers — the three measured verbatims, the five AC1 evasions, the positive and noise controls, negative control included (mika#2639)
	@bash scripts/test-python-installer-guard.sh

test-issue-annotation-guard: ## Refuse a PATCH site that bypasses the comment-target guard, and pin its negative behaviour (mika#2552)
	@bash scripts/check-issue-comment-patch-guard.sh
	@bash scripts/test-annotate-issue-token-comment.sh

check-cta-primitives: ## Refuse a hand-rolled CTA outside <Button>, and pin the guard's negative behaviour (mika#1801)
	@bash scripts/check-cta-primitives.sh
	@bash scripts/test-check-cta-primitives.sh

test-shared-checkout-guard: ## Pin the shared-checkout guard (both modes) and its run_shell wiring, negative control included (mika#2107 / mika#2449)
	@bash scripts/test-guard-shared-checkout.sh
	@bash scripts/test-shell-exec-guard.sh

verify-no-secret-in-setenv: ## Verify no secret-shaped var reaches bwrap via --setenv (mika#2039 R7/R14/R15)
	@bash scripts/verify-no-secret-in-setenv.sh
	@bash scripts/test-verify-no-secret-in-setenv.sh

verify-egress-no-log: ## Enforce no-log discipline on the egress substrate + pin the guard's negative behaviour + the runtime audit's declared event list (mika#1810 E4 / mika#2054 / mika#2788)
	@bash scripts/verify-egress-no-log.sh
	@bash scripts/test-verify-egress-no-log.sh
	@bash scripts/test-audit-egress-no-log.sh

verify-egress-manifest: ## Enforce manifest<->code lockstep on outbound sinks + pin the guard's four directions (mika#2408)
	@bash scripts/verify-egress-manifest.sh --report
	@bash scripts/test-verify-egress-manifest.sh

test-dispatch-symmetry: ## Verify dev-pilot and dev-groom handlers are structurally symmetric (mika#893 R5)
	@bash scripts/test-dispatch-symmetry.sh

test-smoke-webhook-chain: ## Verify the inbound-chain probe classifies each verdict, silence included (mika#2135)
	@bash scripts/test-smoke-webhook-chain.sh

check-byte-slices: ## Reject byte offsets into text that can miss a char boundary + pin the guard's negative behaviour (mika#764 / mika#2103)
	@bash scripts/check-byte-slices.sh
	@bash scripts/test-check-byte-slices.sh

check-substrate-leak: ## Reject substrate-config detail reaching the LLM + pin the guard's negative behaviour (mika#1783 / mika#1964)
	@bash scripts/check-substrate-leak.sh
	@bash scripts/test-check-substrate-leak.sh

check-image-tags-immutable: ## Reject image tags not derived from the commit sha + pin the guard's negative behaviour (mika#2143)
	@bash scripts/check-image-tags-immutable.sh
	@bash scripts/test-check-image-tags-immutable.sh

check-dispatch-seats-declared: ## Reject drift between KNOWN_DISPATCH_SEATS and .github/labels.yml + pin the guard's negative behaviour (mika#2092)
	@bash scripts/check-dispatch-seats-declared.sh
	@bash scripts/test-check-dispatch-seats-declared.sh

check-pilot-turn-ceiling-labels: ## Reject a PILOT_LABEL_TURN_CEILINGS key not declared in .github/labels.yml + pin the guard's negative behaviour (mika#2542)
	@bash scripts/check-pilot-turn-ceiling-labels.sh
	@bash scripts/test-check-pilot-turn-ceiling-labels.sh

check-root-files: ## Reject a tracked file at the repo root that scripts/root-files-declared.txt does not declare + pin the guard's negative behaviour (mika#2760)
	@bash scripts/check-root-files.sh
	@bash scripts/test-check-root-files.sh

check-release-debuginfo: ## Reject a [profile.release] that strips the line tables a wedged binary needs + pin the guard's negative behaviour (mika#1719)
	@bash scripts/check-release-debuginfo.sh
	@bash scripts/test-check-release-debuginfo.sh

check-release-tag: ## Classify a release tag offline: vX.Y.Z-rc.N is a prerelease, never latest — install.sh installs latest (mika#2890)
	@bash scripts/test-release-tag.sh

check-install-major-gate: ## install.sh stops before a major change and names the migration guide, hors réseau (mika#2897)
	@bash scripts/test-install-major-gate.sh

check-suite-wiring: ## Reject a suite on disk that no workflow reaches and the registry does not declare + pin the guard's negative behaviour (mika#2761)
	@bash scripts/check-suite-wiring.sh
	@bash scripts/test-check-suite-wiring.sh

test-verify-npm-publish: ## Exercise the post-publish verification hors réseau — AC1 (visible au 6e essai) et AC2 (jamais visible) (mika#2566)
	@bash scripts/test-verify-npm-publish.sh

check-pilot-instruction-paths: ## Reject host-workspace paths in the surface a pilot loads without asking + pin the guard's negative behaviour (mika#2108)
	@bash scripts/check-pilot-instruction-paths.sh
	@bash scripts/test-check-pilot-instruction-paths.sh

verify-no-sigpipe-grep: ## Reject `printf|echo | grep -q` under pipefail (SIGPIPE trap, mika#2055)
	@bash scripts/verify-no-sigpipe-grep.sh
	@bash scripts/test-verify-no-sigpipe-grep.sh

test-pilot-egress-proxy: ## Verify the pilot egress-proxy status tap + framing (mika#1901, #2317)
	@python3 -B scripts/test-pilot-egress-proxy-status.py
	@python3 -B scripts/test-pilot-egress-keepalive.py

verify-bundled-skills: ## Verify structural invariants on bundled skills — pre-merge counterpart to AC2 (mika#1575)
	cargo run -q --bin verify-bundled-skills

lint: ## Run clippy
	cargo clippy

fmt: ## Format code
	cargo fmt

check: fmt lint test ## Format, lint, and test
