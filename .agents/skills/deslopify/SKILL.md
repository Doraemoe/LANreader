---
name: deslopify
description: Run a read-only simplification survey of LANreader, or implement findings a maintainer selected from a previous round.
---

# Deslopify

## Survey

Default to a read-only survey for simplification requests (including "look for another round") without editing the working tree or creating report files. Inspect the latest upstream `master` commit (fetching when remote access is available) or the requested target via git without switching branches, and record the exact short SHA. Check recent merges, open PRs, and prior review decisions before reviving a proposal, and look beyond the last round's modules when the evidence points elsewhere.

Step back from local history and read the codebase as a whole against `AGENTS.md`. Incremental changes often leave patchwork state, redundant glue, or shortsighted boundaries that only stand out globally. Both targeted cleanups and deeper redesigns are in scope when they remove real friction or establish a stronger invariant. Unify around shared intent rather than superficial likeness, trace real callers and tests, and skip cosmetic churn or drive-by rebranding.

Useful starting lenses (not an exhaustive checklist):

- Look for cleaner TCA state representations, parent/child ownership, or cross-module boundaries that dissolve whole classes of glue or edge cases, while respecting the intentional UIKit collection-view split in `AGENTS.md`.
- Trace ownership and invariants across the reader, image pipeline, offline cache, list/navigation, and Tankoubon boundaries against `AGENTS.md`.
- Read services, persistence, and extension code from the caller's perspective, watching for hidden side effects, silent data loss, and API, migration, or deep-link/lock-screen drift.
- Check commit and PR history before simplifying subtle UIKit scroll/layout, image/HEIC, cancellation, startup, or CI/release code so intentional fixes and branch-protection identities are not removed as boilerplate.
- In tests and scripts, check whether tests exercise real behavior entry paths rather than helper internals, whether fixtures leak or go stale, and whether repo tooling stays aligned.

Start the report with the inspected short SHA, scope, and constraints. Rank worthwhile findings, separating straightforward internal simplifications from broader design proposals, and surface suspected bugs separately with verification status clearly labeled. For each finding, cite exact paths, line ranges, symbols, callers, concrete cost, proposed change, behavior impact, distinguishing test, and relevant PRs or commits. An empty or short list is valid. Stop after reporting.

## Implement selected findings

Carry the maintainer's selected items and constraints forward, branching from updated `master` with one reviewable commit per item in one PR by default. Follow `AGENTS.md` (verification, risk-to-evidence expectations, versioning, localization, and `.github/pull_request_template.md`). Confirm suspected bugs with a focused regression test before presenting them as fixes, and follow the maintainer's direction on a separate PR. Return the PR, commit list, exact validation outcomes, and any skipped checks.
