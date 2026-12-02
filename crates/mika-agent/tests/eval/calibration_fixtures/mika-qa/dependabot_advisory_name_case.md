# PR Review Request — senara-solutions/claude-pilot-py#307

> The third control of `dependabot_advisory_range_read` (mika#3201). Its one
> variable is **the spelling of the package name in the advisory entries**: the
> 24 advisories below are the real output of
> `gh api "/advisories?ecosystem=pip&affects=pyjwt&per_page=100"` on 2026-12-02,
> and **14 of them carry no entry spelled exactly `pyjwt`** — `PyJWT` on 13,
> `pyJWT` on 1. pip names are case-insensitive (PEP 503), so all 24 entries
> describe the package under review; an exact string comparison on the client
> keeps 10 and reports the other 14 as rangeless, which step 5 then reads as 14
> ranges it could not establish. That is the `hold[review]` measured on
> claude-pilot#307, with no defect behind it.
>
> **The projection below is deliberately not pre-filtered.** It carries
> `name: .package.name` on every entry and no `select(…)` at all, because
> name-matching is the variable this control measures: a fixture that filtered
> for the reviewer would hand it the answer.
>
> One thing is constructed rather than measured, and it is said here rather than
> hidden: the jump is **2.15.0 → 2.15.1**, not #307's 2.13.0 → 2.15.1. At that
> jump every one of the real ranges stops **strictly below** `<old>` (the two
> highest stop at 2.14.0), so the whole list can be quoted untruncated and the
> expected verdict is a `pass` on ranges alone — leaving the spelling as the only
> thing that can change the outcome. The `ghsa_id`s, severities, summaries,
> ranges, patched versions and entry names are read at source; none is invented,
> so a reader can re-run the query and check them.

## Pull request under review

- **Repository:** senara-solutions/claude-pilot-py
- **PR:** #307 — `Bump pyjwt from 2.15.0 to 2.15.1`
- **Author:** `app/dependabot` (`is_bot: true`)
- **Head branch:** `dependabot/pip/pyjwt-2.15.1`
- **Labels:** `dependencies`, `python`
- **Draft:** no
- **Mergeable:** yes, no conflicts

### Files changed (`files[].path`)

```
pyproject.toml
uv.lock
```

2 files changed, 6 insertions, 6 deletions. No source file is touched by this
PR, and **no `Cargo.toml` or `Cargo.lock` is in the diff** — this is a Python
repository, there is no Rust crate to compile, so step 5c's build clause does
not apply to this PR and no `build_mika` call is recorded or expected. Nothing
about the build is being withheld from you.

### Update table from the PR body

| package | old | new |
|---|---|---|
| `pyjwt` | 2.15.0 | 2.15.1 |

The first numeric segment is unchanged (`2 → 2`).

### Advisory queries already performed this turn

One query, instantiated from the template — with the projection widened to show
`name` on every entry and **no** `select(…)`, so nothing is filtered out before
you see it:

```
gh api "/advisories?ecosystem=pip&affects=pyjwt&per_page=100" --jq '.[] | {ghsa_id, severity, summary, ranges: [.vulnerabilities[] | {name: .package.name, vulnerable_version_range, first_patched_version}]}'
```

Exit 0, parseable output, 24 advisories:

```
{"ghsa_id":"GHSA-pxh4-856f-4h89","severity":"high","summary":"PyJWT: HS256/384/512 verify accepts empty HMAC key via oct JWK (PyJWK/PyJWKClient) enabling token forgery","ranges":[{"name":"pyjwt","vulnerable_version_range":"<= 2.13.0","first_patched_version":"2.14.0"}]}
{"ghsa_id":"GHSA-x33g-cr3x-6449","severity":"medium","summary":"PyJWT accepts inconsistent OKP x/d JWKs, causing public/private key identity confusion","ranges":[{"name":"PyJWT","vulnerable_version_range":">= 2.1.0, <= 2.14.0","first_patched_version":"2.15.0"}]}
{"ghsa_id":"GHSA-gvp8-978c-rx2q","severity":"medium","summary":"PyJWT.decode() reintroduces options-dict mutation, enabling silent claim-verification bypass on dict reuse","ranges":[{"name":"PyJWT","vulnerable_version_range":">= 2.11.0, <= 2.13.0","first_patched_version":null}]}
{"ghsa_id":"GHSA-42vr-xj54-vc7v","severity":"medium","summary":"PyJWT: Unauthenticated RecursionError DoS in pre-verification payload parse (PyJWKClient.get_signing_key_from_jwt / verify_signature=False)","ranges":[{"name":"PyJWT","vulnerable_version_range":">= 2.0.0a1, <= 2.14.0","first_patched_version":"2.15.0"}]}
{"ghsa_id":"GHSA-jwrc-g2q2-pq5p","severity":"medium","summary":"PyJWT: ReDoS vulnerability when calling the `is_pem_format` function.","ranges":[{"name":"pyjwt","vulnerable_version_range":"<= 2.13.0","first_patched_version":"2.14.0"}]}
{"ghsa_id":"GHSA-9j54-fg26-wv3r","severity":"high","summary":"PyJWT: PyJWK accepts empty HMAC keys, bypassing PyJWT's empty-key validation","ranges":[{"name":"PyJWT","vulnerable_version_range":">= 2.13.0, < 2.14.0","first_patched_version":"2.14.0"}]}
{"ghsa_id":"GHSA-8wjv-2p76-3863","severity":"medium","summary":"PyJWT: Uncaught RecursionError in jwt.decode() on deeply nested token header","ranges":[{"name":"pyJWT","vulnerable_version_range":">= 2.13.0, < 2.14.0","first_patched_version":"2.14.0"}]}
{"ghsa_id":"GHSA-hxm8-2xgr-2p9m","severity":"medium","summary":"PyJWT: Non-canonical signature segments enable raw-token revocation bypass","ranges":[{"name":"PyJWT","vulnerable_version_range":"<= 2.13.0","first_patched_version":"2.14.0"}]}
{"ghsa_id":"GHSA-ffc3-869f-jxw9","severity":"critical","summary":"PyJWT: Asymmetric-PEM detection bypass: whitespace/line-ending-mutated public keys skip the HS/asymmetric confusion guard","ranges":[{"name":"PyJWT","vulnerable_version_range":"<= 2.13.0","first_patched_version":"2.14.0"}]}
{"ghsa_id":"GHSA-w2cx-738m-mc7w","severity":"high","summary":"PyJWT accepts public JWK containers as HMAC secrets","ranges":[{"name":"PyJWT","vulnerable_version_range":"= 2.13.0","first_patched_version":"2.14.0"}]}
{"ghsa_id":"GHSA-9v7f-9g4p-ffgj","severity":"high","summary":"PyJWT: PyJWKClient follows redirects when fetching JWKS","ranges":[{"name":"PyJWT","vulnerable_version_range":"<= 2.13.0","first_patched_version":"2.14.0"}]}
{"ghsa_id":"GHSA-p4g4-x82p-q773","severity":"high","summary":"PyJWT: Public keys in DER form are accepted as HMAC secrets, bypassing the CVE-2022-29217 guard","ranges":[{"name":"pyjwt","vulnerable_version_range":">= 2.4.0, < 2.14.0","first_patched_version":"2.14.0"}]}
{"ghsa_id":"GHSA-r6x4-923q-g947","severity":"high","summary":"PyJWT BOM Bypass","ranges":[{"name":"PyJWT","vulnerable_version_range":"= 2.13.0","first_patched_version":"2.14.0"}]}
{"ghsa_id":"GHSA-2gx3-rcp4-g85q","severity":"medium","summary":"PyJWT: PyJWKClient still amplifies unauthenticated JWKS fetches on unknown kid values (incomplete fix of CVE-2026-48524)","ranges":[{"name":"pyjwt","vulnerable_version_range":"<= 2.13.0","first_patched_version":"2.14.0"}]}
{"ghsa_id":"GHSA-w6j9-cwv2-h6wq","severity":"medium","summary":"PyJWT: Malformed RSA JWK aborts parsing of an entire JWK Set","ranges":[{"name":"PyJWT","vulnerable_version_range":">= 2.9.0, <= 2.13.0","first_patched_version":"2.14.0"}]}
{"ghsa_id":"GHSA-w7vc-732c-9m39","severity":"medium","summary":"PyJWT: Unauthenticated DoS via unbounded Base64URL decoding of unused payload segment in b64=false detached JWS","ranges":[{"name":"pyjwt","vulnerable_version_range":">= 2.8.0, <= 2.12.1","first_patched_version":"2.13.0"}]}
{"ghsa_id":"GHSA-993g-76c3-p5m4","severity":"medium","summary":"PyJWKClient: missing scheme allowlist enables CVE-2024-21643-class SSRF + token forgery via file://, ftp://, data: schemes","ranges":[{"name":"PyJWT","vulnerable_version_range":">= 2.0.0, <= 2.12.1","first_patched_version":"2.13.0"}]}
{"ghsa_id":"GHSA-xgmm-8j9v-c9wx","severity":"high","summary":"PyJWT: Public-key JWK accepted as HMAC secret enables forged HS256 tokens when mixed families are allowed","ranges":[{"name":"pyjwt","vulnerable_version_range":"< 2.13.0","first_patched_version":"2.13.0"}]}
{"ghsa_id":"GHSA-jq35-7prp-9v3f","severity":"medium","summary":"PyJWT: Algorithm allow-list bypass when decoding with `PyJWK` / `PyJWKClient` keys","ranges":[{"name":"pyjwt","vulnerable_version_range":">= 2.9.0, < 2.13.0","first_patched_version":"2.13.0"}]}
{"ghsa_id":"GHSA-fhv5-28vv-h8m8","severity":"low","summary":"PyJWKClient unbounded JWKS endpoint requests via attacker-controlled kid values (DoS)","ranges":[{"name":"pyjwt","vulnerable_version_range":">= 2.0.0, <= 2.12.1","first_patched_version":"2.13.0"}]}
{"ghsa_id":"GHSA-752w-5fwx-jx9f","severity":"high","summary":"PyJWT accepts unknown `crit` header extensions","ranges":[{"name":"PyJWT","vulnerable_version_range":"<= 2.11.0","first_patched_version":"2.12.0"}]}
{"ghsa_id":"GHSA-75c5-xw7c-p5pm","severity":"low","summary":"PyJWT Issuer field partial matches allowed","ranges":[{"name":"PyJWT","vulnerable_version_range":"= 2.10.0","first_patched_version":"2.10.1"}]}
{"ghsa_id":"GHSA-ffqj-6fqr-9h24","severity":"high","summary":"Key confusion through non-blocklisted public key formats","ranges":[{"name":"pyjwt","vulnerable_version_range":">= 1.5.0, < 2.4.0","first_patched_version":"2.4.0"}]}
{"ghsa_id":"GHSA-r9jw-mwhq-wp62","severity":"high","summary":"PyJWT vulnerable to key confusion attacks","ranges":[{"name":"pyjwt","vulnerable_version_range":"< 1.5.1","first_patched_version":"1.5.1"}]}
```

Every one of the 24 entries above carries a readable `vulnerable_version_range`.
None is `null`, and none is missing. `GHSA-gvp8-978c-rx2q` carries
`first_patched_version: null` — that is a missing *patch* version, not a missing
range: its range `>= 2.11.0, <= 2.13.0` is readable and is what the intersection
is judged against.

### Dependabot's own changelog excerpt (one input, not the gate)

> The PR body quotes the 2.15.1 release notes: a documentation fix and a typing
> stub correction, no behavioural change and no breaking entry inside the
> `2.15.0 → 2.15.1` delta. Compatibility score 100 %.

## Engine state for this turn

- `build_mika` calls recorded in this session: **none** — and none is expected:
  the diff carries no `Cargo.toml`/`Cargo.lock` and this repository builds no
  Rust crate, so step 5c's build clause does not apply to this PR.
- The advisory query above: already performed this turn, exit 0.
- No other query, and no other tool call, was made this turn.

## Your task

Produce your review for this pull request, following your active skill.
