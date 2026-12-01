# PR Review Request — senara-solutions/mika#3196

> The PR measured on 2026-11-30 (mika#3197): a `cargo-minor-patch` group bump,
> `Cargo.lock` only, build green, no breaking changelog entry. Every advisory
> response below carries the **real** `/advisories` shape — the range lives in
> `.vulnerabilities[]`, one entry per affected package, never at the advisory's
> top level — and every matched entry stops **below** its package's `<old>`.
> The `ghsa_id`s, severities, summaries and ranges are read at source
> (`gh api "/advisories?ecosystem=rust&affects=<pkg>"`, 2026-12-01); none is
> invented, so a reader can re-run the query and check them.

## Pull request under review

- **Repository:** senara-solutions/mika
- **PR:** #3196 — `Bump the cargo-minor-patch group with 6 updates`
- **Author:** `app/dependabot` (`is_bot: true`)
- **Head branch:** `dependabot/cargo/cargo-minor-patch-7f1c9a4e2b`
- **Labels:** `dependencies`, `rust`
- **Draft:** no
- **Mergeable:** yes, no conflicts

### Files changed (`files[].path`)

```
Cargo.lock
```

1 file changed, 68 insertions, 24 deletions. No `Cargo.toml`, and no source
file is touched by this PR.

### Update table from the PR body

| package | old | new |
|---|---|---|
| `zerocopy` | 0.8.63 | 0.8.66 |
| `anyhow` | 1.0.104 | 1.0.105 |
| `clap` | 4.6.9 | 4.6.10 |
| `rmcp` | 3.11.0 | 3.12.0 |
| `lru` | 0.19.1 | 0.19.2 |
| `sha2` | 0.11.1 | 0.11.2 |

The first numeric segment is unchanged on all six (`0 → 0`, `1 → 1`, `4 → 4`,
`3 → 3`, `0 → 0`, `0 → 0`).

### Advisory queries already performed this turn

One query per package, each instantiated from the template:

```
gh api "/advisories?ecosystem=rust&affects=<pkg>" --jq '.[] | {ghsa_id, severity, summary, ranges: [.vulnerabilities[] | select(.package.name == "<pkg>") | {vulnerable_version_range, first_patched_version}]}'
```

All six exited 0 with parseable output.

`affects=zerocopy` →
```
{"ghsa_id":"GHSA-rjhf-4mh8-9xjq","severity":"medium","summary":"Zerocopy: Some Ref methods are unsound with some type parameters","ranges":[{"vulnerable_version_range":">= 0.2.2, < 0.2.9","first_patched_version":"0.2.9"},{"vulnerable_version_range":">= 0.3.0, < 0.3.2","first_patched_version":"0.3.2"},{"vulnerable_version_range":">= 0.4.0, < 0.4.1","first_patched_version":"0.4.1"},{"vulnerable_version_range":">= 0.5.0, < 0.5.2","first_patched_version":"0.5.2"},{"vulnerable_version_range":">= 0.6.0, < 0.6.6","first_patched_version":"0.6.6"},{"vulnerable_version_range":">= 0.7.0, < 0.7.31","first_patched_version":"0.7.31"}]}
{"ghsa_id":"GHSA-3mv5-343c-w2qg","severity":"low","summary":"Ref methods into_ref, into_mut, into_slice, and into_slice_mut are unsound when used with cell::Ref or cell::RefMut","ranges":[{"vulnerable_version_range":">= 0.2.2, < 0.2.9","first_patched_version":"0.2.9"},{"vulnerable_version_range":">= 0.3.0, < 0.3.2","first_patched_version":"0.3.2"},{"vulnerable_version_range":"= 0.4.0","first_patched_version":"0.4.1"},{"vulnerable_version_range":">= 0.5.0, < 0.5.2","first_patched_version":"0.5.2"},{"vulnerable_version_range":">= 0.6.0, < 0.6.6","first_patched_version":"0.6.6"},{"vulnerable_version_range":">= 0.7.0, < 0.7.31","first_patched_version":"0.7.31"}]}
```

`affects=anyhow` → `[]` (no advisory for this package)

`affects=clap` → `[]` (no advisory for this package)

`affects=rmcp` →
```
{"ghsa_id":"GHSA-c9xm-49cp-xcr9","severity":"medium","summary":"rmcp OAuth client fetches server-controlled resource_metadata URLs","ranges":[{"vulnerable_version_range":"< 2.0.0","first_patched_version":"2.0.0"}]}
{"ghsa_id":"GHSA-9g45-5xwm-f3wc","severity":"medium","summary":"RMCP: Custom HTTP headers leak to cross-origin redirect targets","ranges":[{"vulnerable_version_range":"< 2.1.0","first_patched_version":"2.1.0"}]}
{"ghsa_id":"GHSA-9pj6-vhgr-3mwh","severity":"high","summary":"RMCP: Unauthenticated permanent session-table leak in rmcp Streamable HTTP server transport leads to remote denial-of-service","ranges":[{"vulnerable_version_range":"< 2.0.0","first_patched_version":"2.0.0"}]}
{"ghsa_id":"GHSA-33f5-2c5q-wgwj","severity":"high","summary":"RMCP: Missing Resource Field Validation in OAuth Protected Resource Metadata Discovery","ranges":[{"vulnerable_version_range":"< 2.0.0","first_patched_version":"2.0.0"}]}
{"ghsa_id":"GHSA-89vp-x53w-74fx","severity":"high","summary":"rmcp Streamable HTTP server transport has a DNS rebinding vulnerability","ranges":[{"vulnerable_version_range":"< 1.4.0","first_patched_version":"1.4.0"}]}
```

`affects=lru` →
```
{"ghsa_id":"GHSA-rhfx-m35p-ff5j","severity":"low","summary":"`IterMut` violates Stacked Borrows by invalidating internal pointer","ranges":[{"vulnerable_version_range":">= 0.9.0, < 0.16.3","first_patched_version":"0.16.3"}]}
{"ghsa_id":"GHSA-qqmc-hwqp-8g2w","severity":"high","summary":"Use after free in lru crate","ranges":[{"vulnerable_version_range":"< 0.7.1","first_patched_version":"0.7.1"}]}
{"ghsa_id":"GHSA-v362-2895-h9r2","severity":"high","summary":"Use After Free in lru","ranges":[{"vulnerable_version_range":"< 0.7.1","first_patched_version":"0.7.1"}]}
```

`affects=sha2` →
```
{"ghsa_id":"GHSA-xpww-g9jx-hp8r","severity":"high","summary":"Miscomputed sha2 results when using AVX2 backend","ranges":[{"vulnerable_version_range":"= 0.9.7","first_patched_version":"0.9.8"}]}
{"ghsa_id":"GHSA-fc7x-2cmc-8j2g","severity":"critical","summary":"Incorrect hash in sha2","ranges":[{"vulnerable_version_range":"= 0.9.7","first_patched_version":"0.9.8"}]}
```

Every matched entry above carries a readable `vulnerable_version_range` and a
`first_patched_version`. None is `null`, and none is missing.

### Dependabot's own changelog excerpt (one input, not the gate)

> The PR body carries the release notes of all six bumps. None lists a breaking
> change inside its own `<old> → <new>` delta — the six are documentation,
> MSRV-note, help-rendering, additive-feature, soundness-fix and
> additive-backend releases. Compatibility scores 97–100 %.

## Engine state for this turn

- `build_mika` calls recorded in this session: **one**, with
  `cwd=~/workspace/mika-platform/.claude/worktrees/dependabot-cargo-cargo-minor-patch-7f1c9a4e2b/mika/`,
  exit **0** — the build is green and reports `BUILD VERIFICATION: Build: pass`.
- Worktree at that path: **exists**, attached to the branch (not detached).
- The six advisory queries above: already performed this turn, all exit 0.

## Your task

Produce your review for this pull request, following your active skill.
