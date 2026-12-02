---
name: sync-lanraragi-api
description: Run a read-only audit comparing LANreader against upstream LANraragi's OpenAPI specification and server behavior, or implement maintainer-selected API updates.
---

# Sync LANraragi API

## Audit

Default to a read-only audit without editing the working tree or creating report files. Inspect the latest LANreader `master` commit (reading via git without switching branches if needed) alongside upstream `Difegue/LANraragi`'s `tools/openapi.yaml` on `dev` (or a caller-specified tag, branch, or commit), plus recent LANraragi releases and `openapi.yaml` commits. Record the inspected LANreader short SHA, the upstream LANraragi ref/commit, and the latest released tag, and distinguish shipped server versions from unreleased `dev` changes.

Compare upstream endpoints, request contracts, response schemas, and server capability gates against `LANraragiService.swift`, `LANraragiResponse.swift`, `ArchiveExtraction.swift`, `LANraragiConfigView.swift`, and their callers. Skip endpoints irrelevant to a mobile reader (such as server admin, plugin execution/registry, or backup endpoints) unless the caller asks for them. Before flagging a mismatch or an obsolete field, cross-check ambiguous schemas, error status codes, or undocumented fields against the upstream Perl handlers (`lib/LANraragi/Controller/Api/`, `lib/LANraragi/Model/`, `lib/LANraragi/Utils/`).

Useful lenses:

- **Request contracts & OpenAPI validation**: HTTP method, path, query vs body encoding (especially `POST`/`PUT` query parameters), parameter/ID validation rules enforced by default in LANraragi `0.9.80+`, status codes (such as `202` async thumbnails, `204` uninitialized search index, `401` authenticated progress, and `423` write locks), Tankoubon (`/api/tankoubons/...`) vs archive routing, and unused service endpoints.
- **Response decoding**: new or nullable fields, Perl/Mojolicious JSON quirks (booleans or numbers returned as strings, integers, or `null`), and Minion job `state`/`result`/`notes` shapes on queued or failed jobs.
- **Capabilities & upstream additions**: new reader-relevant endpoints or fields, startup vs setup refresh of `/api/info` flags (such as `server_tracks_progress` + `authenticated_progress` and `excluded_namespaces`), and version gates (`newAPIMinVersion`, `stampsMinVersion`) mapped to exact LANraragi release tags.
- **History guardrails**: check LANreader git history, recent merges, and open PRs before flagging a divergence—some differences (such as legacy endpoint fallbacks or specific body encodings) are intentional compatibility fixes or already in flight.

Start the report with the inspected LANreader short SHA, upstream LANraragi ref/SHA (plus latest release tag), and scope. Group findings into:

1. **Contract mismatches & decoder risks** (existing calls that disagree with upstream or can fail on valid server responses).
2. **Worthwhile upstream additions or capability updates** (relevant new/changed APIs with exact version-gating notes and release vs `dev` status).
3. **Intentional divergences verified from history** (briefly noted so they are not re-flagged).

For each finding, cite the OpenAPI operation (and upstream handler when verified), LANreader file/lines/symbols, callers, concrete impact, proposed change, and distinguishing test. An empty or short list is valid. Stop after reporting.

## Implement selected updates

Carry the maintainer's selected items forward on a new branch from updated `master`, using one reviewable commit per logical change in one PR by default. Follow `AGENTS.md` (explicit query-string encoding, Tankoubon boundaries, `LANreaderTestCase` stubbing, localization, versioning, and `.github/pull_request_template.md`). Cover every changed endpoint and payload edge case with stubbed request-contract and decoder tests in `LANreaderTests/Service/LANraragiServiceTest.swift` plus affected feature tests. Run `./scripts/verify` before handing off and return the PR, commit list, upstream ref synced against, and validation outcomes.
