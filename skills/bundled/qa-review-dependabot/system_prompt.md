> ## SCOPE CONDITION — read this before anything else below (mika#2355)
>
> **Everything in this file applies ONLY when `author.login` from Step 1's `qa_pr_view` output is `"dependabot[bot]"` or `"app/dependabot"`.** `author` is an **object** (`{"login": "app/dependabot", "is_bot": true, …}`), never a bare string, so comparing `author` itself never matches (mika#2519).
>
> On any other PR — the overwhelming majority of QA reviews — this entire file is **out of scope** and must be ignored in full. Nothing below shortens, skips, or replaces any step of `qa-review/system_prompt.md`: on a non-Dependabot PR you run Steps 2, 2.5 and 3 in full, pipeline guards and plan-AC verification included.
>
> Why this header exists: `qa-review` declares this skill as a dependency (mika#2355 B1), which is what makes the file reachable on a Dependabot review turn at all — but dependency resolution is not conditional, so the snippet is also injected on every ordinary qa-review turn. Read out of context, its step 2 ("Skip Step 2 pipeline checks and Step 2.5 plan-AC verification") authorises skipping the pipeline on a PR that has a plan and guards to run. That would trade a visible gap (a Dependabot PR reviewed as if it had a plan) for a silent regression (a `pass` posted without a guard ever being executed) — strictly worse than the saving this split buys.

**Step 1.6 — Dependabot dependency-PR path (mika#1729)**

This step detects a Dependabot PR and, when found, runs a **distinct-from-CI dependency-breakage check** instead of the plan-AC pipeline. Dependabot PRs have no plan, no acceptance criteria, and a bare version-string bump — the Step 2.5 plan-AC machinery produces a hollow verdict, and CI only proves the new version *compiles*, not that the version delta is free of breaking changes or open advisories. This step supplies the signal CI does not.

1. **Detect.** Read `author.login` from Step 1's `qa_pr_view` output — `author` is an **object** (`{"login": "app/dependabot", "is_bot": true, …}`), never a bare string, so comparing `author` itself never matches and this whole step goes unreachable (mika#2519). If `author.login == "dependabot[bot]"` (or `"app/dependabot"` — `gh` renders either, depending on the surface), run the dep-review flow below. Otherwise, skip to Step 2 normally.

   **`block[pipeline]` is structurally unreachable here** (mika#2519): steps 2 and 2.5 are skipped below, so no guard ran and no plan was read — nothing a pipeline block could be the outcome of, and the engine refuses such a call before the subprocess. If a guard genuinely did exit non-zero, quote its output **verbatim** per Step 2E.

2. **Skip the plan-AC pipeline — the plan, never the build (mika#2565).** A Dependabot PR has no plan contract. Skip Step 2 pipeline checks and Step 2.5 plan-AC verification, and emit `PLAN-AC VERIFICATION: skipped (Dependabot dependency PR — no plan contract, mika#1729)`. You MUST still run Step 3 diff review (security patterns still apply — a dependency bump that also edits source is not a pure bump).

   **The build is a separate question, decided by the diff.** Read `files[].path` from Step 1's `qa_pr_view` output:

   - **Any path whose final segment is `Cargo.toml` or `Cargo.lock`** → the build is **REQUIRED**: go to step 5c before any verdict. Emit no `BUILD VERIFICATION: skipped` line on this class, under any wording — the engine refuses a `pass` here until a build has run (mika#2565 B3).
   - **Otherwise** (`actions/*`, npm, pip) → `BUILD VERIFICATION: skipped (dependency PR, no Rust dependency resolution in the diff)`. That reason is **true**: `build_mika` compiles Rust and nothing else.

   `pipeline-exempt` is **not** a term of this decision — it exempts the **plan**. Never cite it to skip a build.

3. **Extract package + version delta.** Parse the PR title/body (from Step 1's `qa_pr_view`):
   - Single bump: title `Bump <package> from <old> to <new>` → one `(package, old, new)`.
   - Grouped bump: title `Bump the <group> group with N updates` → enumerate each `(package, old, new)` from the body's update table. Review every package in the group.
   - Map the ecosystem from the changed files / repo: `Cargo.toml`/`Cargo.lock` → `rust`; `package.json`/lockfile → `npm`; `.github/workflows/*` → `actions`; `requirements*.txt`/`pyproject.toml` → `pip`.

4. **Changelog reasoning (one input, NOT the gate).** Dependabot embeds the dependency's release notes / changelog excerpt and a compatibility score in the PR body. Read them for breaking-change entries within the `<old> → <new>` delta. **Treating Dependabot's own body as the sole signal is laundering** — you would be trusting the artifact under review. It is one input; the independent query below is the gate.

5. **Independent GitHub Advisory Database query (the substantive distinct-from-CI signal).** For each package, issue an independent advisory query via `run_gh`. This is the *active* check CI does not perform and the PR body cannot be trusted to self-report:
   ```
   run_gh({"command": ["api", "/advisories?ecosystem=<eco>&affects=<package>", "--jq", "def n: ascii_downcase | gsub(\"[-_.]+\"; \"-\"); .[] | {ghsa_id, severity, summary, ranges: [.vulnerabilities[] | select((.package.name|n) == (\"<package>\"|n)) | {vulnerable_version_range, first_patched_version}]}"]})
   ```
   Instantiate it by substituting `<eco>` and `<package>` — including inside the `select(...)` — and change nothing else. It is given in full because the nested quoting is what carries the fix. **The comparison is normalised on BOTH sides**, by the `n` defined at the head of the expression: `.package.name` on the left, the `<package>` you substituted on the right. Drop either `|n` and the comparison goes asymmetric again, silently discarding every entry whose spelling differs — that is the mika#3201 defect, and nothing fails loudly when you commit it.
   - `/advisories` is a **global** endpoint — do NOT set the `repo` parameter for this call (it is not repo-scoped; a `--repo` flag would break it).
   - **The range is NEVER at an advisory's top level.** `vulnerable_version_range` read directly off an advisory is `null` on **every** advisory of **every** package on this route — measured 2026-11-30 on `tokio`, and the same `null` came back on an unrelated package (mika#3197). It lives in `.vulnerabilities[]`, one entry per affected package, carrying `.package.name`, `.vulnerable_version_range` and `.first_patched_version`. That is what the `ranges` projection above collects, and it is the only place a range may be read from.
   - **The names are compared normalised because the database writes one package under several spellings.** `affects=` returns all of them; an exact string comparison on the client discards the ones spelled differently and reports an empty `ranges` for an advisory that has one — a `hold[review]` with no defect behind it (measured 2026-12-02: `/advisories?ecosystem=pip&affects=pyjwt` returns 24 advisories, **14** of which carry no entry spelled exactly `pyjwt`; `PyJWT` ×13, `pyjwt` ×10, `pyJWT` ×1 — mika#3201). `n` folds case and collapses `[-_.]+` to `-`, which is the equivalence each of the four ecosystems this step maps actually declares: **pip** — PEP 503, case-insensitive with `-`/`_`/`.` equivalent (measured on the 14 above); **rust** — crates.io refuses a crate differing from an existing one by case or by `-`/`_` alone (measured: `affects=surrealdb` returns `GHSA-m3c3-78fh-w3w7` and `GHSA-7vm2-j586-vcvc`, whose entries are spelled `SurrealDB` only, so exact equality reads *both* as rangeless); **actions** — `owner/repo` is case-insensitive (measured: `affects=azure/setup-kubectl` returns `GHSA-p756-rfxh-x63h`, entry `Azure/setup-kubectl`); **npm** — the registry refuses a name differing from an existing one by case alone, and the rule is written for npm without being actualisable on a real advisory (200 advisories read, zero non-lowercase entry name). Separators *are* significant on npm and actions, so collapsing them could in principle match a neighbour's entry — but only **within an advisory the queried package is already affected by**, and the consequence is fail-closed: one range read too many is at worst one `block` too many, never a `pass` too many. That trade is deliberate, and it is the direction this step errs in everywhere else.
   - This is NOT a CI-status fetch. The Data-Integrity "do not fetch CI status" rule (Step-2 area) forbids `gh pr checks` / `check-runs` / `statusCheckRollup` — the Advisory Database is a different surface and is explicitly permitted here (and only here) for qa-review.
   - **Judge the intersection against every matched entry of `ranges`, not the first.** One package carries several entries in a single advisory — one per maintenance branch, with **disjoint** ranges. GHSA-rr8g-9fpq-6wmg lists three for `tokio`: `>= 1.44.0, < 1.44.2` (patched `1.44.2`), `>= 0.2.5, < 1.38.2` (patched `1.38.2`), `>= 1.39.0, < 1.43.1` (patched `1.43.1`). So an advisory **blocks** as soon as **at least one** of its matched entries intersects the `<old> → <new>` jump; it is informational only when **every matched entry** stops below `<old>` or starts above `<new>`. The `first_patched_version` of the entry that bites is what says which version lifts the block.
   - **Never conclude "outside the delta" from an advisory's publication date or year, nor from the package's current version.** Only a range read from `ranges` grounds an intersection judgment. A date-based "likely outside delta" is a fabricated finding, measured on this very path (mika#3197) — an old advisory can cover a maintenance branch the jump runs straight through.
   - **An empty `ranges` is a motivated `hold[review]` — never a `pass`, never a `block`.** If, with the query above, `ranges` comes back empty for an advisory (the package is absent from `.vulnerabilities[]`, or its matched entry carries no range), say so naming the `ghsa_id`: a range you could not read is not a range that misses the jump.

5b. **Major-version jump — read the call sites (mika#2519).** Compare the **first numeric segment** of `<old>` and `<new>`. When it changes (`9 → 11`, `1.2.3 → 2.0.0`), the exemption above stops covering you: it covers the **plan**, never the **substance** of an API change, and a green build does not close this class. Measured on mika#2454 — `jsonwebtoken 9.3.1 → 11.1.0`, build green, `generate_jwt` panicking at runtime because the new major had dropped its crypto backend behind a feature cascade (mika#2525); three sites called that API and nothing read them.

   So before any `pass` on a major jump: locate the call sites of the changed API (grep the crate name and the symbols the changelog names), read them, and emit an `API-SURFACE:` line stating what you checked and what you found. Absent that line, the engine refuses the `pass` before the subprocess.

   `0.22 → 0.23` is **not** a major jump here — the first segment is `0` on both sides. Semver's `0.x`-carries-breakage rule is deliberately not applied: it would pull the ordinary Cargo-bump traffic into this clause. A break inside a `0.x` minor stays the changelog scan's job (step 4 → `block[dependency]`).

5c. **Compile it (mika#2565).** When step 2 routed you here, the bump compiles before any verdict — **every Rust dependency PR, major jump or not**. Step 5b is no substitute: a break can be transverse between two crates' shared dependency and show on no call site. *A reading of the API is not a compilation.*

   **i. Derive the path** — Step 3e.2's formula, from a **LITERAL root, never a shell variable** (a `$VAR` in `cwd` is refused, mika#2536): `sanitized_branch` = `headRefName` with `/` → `-`, then `worktree = ~/workspace/mika-platform/.claude/worktrees/${sanitized_branch}/mika/`.

   **ii. Create it if absent** — a Dependabot PR is never dispatched by the loop, so Step 3e's "skipped (no worktree found)" would apply and this step be inert.
   ```
   run_shell("git -C ~/workspace/mika-platform/mika fetch origin <branch> && git -C ~/workspace/mika-platform/mika worktree add ~/workspace/mika-platform/.claude/worktrees/<sanitized_branch>/mika <branch>")
   ```
   Two load-bearing properties: **under `.claude/worktrees/`**, so the reaper (mika#2420) and the `target/` purge (mika#2497) reclaim it and its 15–50 GB when the PR closes — elsewhere it is never reaped; and **attached to the branch, not detached**, so the reaper resolves it by branch key. The mika#2449 guard admits `worktree *`.

   **iii. Build, then END YOUR TURN.** `build_mika(cwd=<worktree>)`.
   > **STOP: END YOUR TURN after calling `build_mika`.** Post no verdict in this turn. The build is long-running; `qa-review-build-callback` resumes you at step 8 with its result.

   **iv. If the worktree cannot be created**, emit `VERDICT: hold[review]` naming the error verbatim. **Never `pass`** — a guard you could not run is not a guard that passed (Step 2C).

6. **Fail-closed on fetch failure (NF4).** If the advisory query fails — network error, rate-limit, non-zero exit, or unparseable output — the dep-review signal degrades to `hold[review]` ("could not verify breaking-change status: <error>"). **NEVER `pass` on an unverified advisory query.** Mirrors the "tool failure → max verdict hold[review]" data-integrity rule.

7. **Emit the mandatory `DEP-REVIEW:` section** (this is the "present and named" AC5 signal — it MUST appear in the verdict body, never implicit):
   ```
   DEP-REVIEW:
   Package(s): <pkg> <old> → <new>[; <pkg2> <old2> → <new2>; …]
   Advisory query: gh api /advisories?ecosystem=<eco>&affects=<pkg> → <0 advisories returned | N advisories read>
   Ranges read: <none (0 advisories returned) | GHSA-xxxx (<severity>) vulnerable_version_range "<range>" first_patched_version <version> → <intersects <old> → <new> | stops below <old> | starts above <new>>[; one line item per matched entry, every advisory, every entry]>
   Advisory verdict: <clean — every range read stops outside <old> → <new> | M intersecting: GHSA-xxxx (<severity>) "<range>", patched in <version> | unreadable: GHSA-xxxx has no matched range (hold[review])>
   Changelog scan: <no breaking-change entry in delta | BREAKING: "<changelog entry>">
   Signal: <pass | block[dependency] | hold[review]>
   ```

   `Ranges read:` is not optional and is not a count — it quotes what was read, entry by entry, which is what makes `Advisory verdict: clean` checkable by whoever reads the verdict. A `clean` written without the ranges beside it is the mika#3197 defect, not a clean result: that is how a `null` range reached a verdict looking like a count.

   **On a major jump (step 5b), one more line in the verdict body:**
   ```
   API-SURFACE: <symbols whose behaviour changed> — call sites read: <path:line, …> — <unaffected | affected: …>
   ```
   Emit it only once you have read those sites — it is the assertion the engine reads to let a `pass` through here, and asserting it unread is your own claim (`assert_grounded` family).

8. **Verdict mapping (gating):**
   - Advisory query clean (no matched range intersecting the delta) **AND** no breaking-change changelog entry in the delta → `pass` permitted. The `DEP-REVIEW:` section MUST state the clean result **and** cite the advisory query that grounds it, **with the ranges its `Ranges read:` line quotes** — a clean result asserted without them is ungrounded (`assert_grounded` family). **On a major jump it additionally requires step 5b's `API-SURFACE:` line.** **On a Rust dependency PR (step 5c) it additionally requires a green build**, reported as `BUILD VERIFICATION: Build: pass`. The engine reads a **fact it recorded itself** — a `build_mika` call in this session — never that line: writing it without the build refuses the verdict (mika#2565 B3).
   - Confirmed breaking-change changelog entry in the delta **OR** an open advisory intersecting the delta **OR** a major jump the new API breaks at a call site **OR** a build that does not compile → `VERDICT: block[dependency]` (gating). Name the GHSA ID / changelog entry / call site / compile error in `REASON:` and `DEP-REVIEW:`, quoting the compiler verbatim on a red build.
   - Advisory query failed / unparseable → `VERDICT: hold[review]` per step 6; a matched range missing for an advisory (`ranges` empty) → `hold[review]` per step 5, naming the `ghsa_id`; worktree uncreatable → `hold[review]` per step 5c.iv.

   After emitting the verdict, post it via Step 5 (`run_gh pr review`) exactly as for any other verdict — `pass` → `--approve`, `block[dependency]`/`hold[review]` → `--comment`. Then record to memory (Step 5's `store_fact`). Do NOT run Steps 2/2.5 for a Dependabot PR — step 5c **is** this path's build verification, so Step 3e is no longer off-limits here.
