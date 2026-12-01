# LANreader Agent Guide

Source of truth for agent and contributor workflows in this repository.

## Project Facts & Commands

- Default branch: `master`. Project: `LANreader.xcodeproj`. Schemes: `LANreader`, `Action`. Test target: `LANreaderTests`.
- Prefer the repo scripts over raw `xcodebuild` commands: `./scripts/bootstrap`, `./scripts/check-repo`, `./scripts/lint`, `./scripts/test-ios`, `./scripts/verify-changes`, `./scripts/verify`. They use standard Xcode paths by default; set `LANREADER_USE_LOCAL_XCODE_ENV=1` only if you want repo-local caches under `.codex/`.
- Active GitHub workflows: `.github/workflows/ci.yml` and `.github/workflows/manual-ipa-release.yml` (local unsigned IPA packaging is also supported).
- CI runs `./scripts/verify` on `xcode-27` (Xcode 27.2 at `/Applications/Xcode_27.2.app`), destination `platform=iOS Simulator,OS=27.2,name=iPad Pro 11-inch (M5)`, cancelling stale runs, verifying merged `master`, and uploading failed `.xcresult` bundles.
- Branch protection and manual releases (`<MARKETING_VERSION>-<CURRENT_PROJECT_VERSION>`, which do not rerun tests) both require the matrix-generated `verify (platform=iOS Simulator,OS=27.2,name=iPad Pro 11-inch (M5))` check name; preserve that identity when editing CI.
- Key areas: `LANreader/Common/` (shared archive list, batch actions, lock screen), `LANreader/Page/` (reader, paging, image cells, details), `LANreader/Service/` (LANraragi API, image handling, translation, logging, feedback), `LANreader/Database/` (GRDB), `Action/` (Save URL extension), `ci_scripts/` (macro trust), `.agents/skills/` (repo-local skills such as `deslopify`).

## Architecture & Working Rules

- Mixed SwiftUI/UIKit app using The Composable Architecture (TCA), `Dependencies`, and `GRDB`/`GRDBQuery`. Keep changes aligned with existing patterns; do not rewrite features into another architecture as drive-by cleanup.
- `UIArchiveList.swift`, `UIPageCollection.swift`, and their cells/controllers intentionally use `UICollectionView` to avoid poor performance seen with pure SwiftUI `LazyVStack`/`LazyHStack`. Do not replace them with pure SwiftUI containers unless explicitly requested and performance is re-validated. When changing reader, archive-grid, or cache-list behavior, inspect the SwiftUI layer and UIKit controller/cell together.
- Reader navigation crosses three ownership layers: `ArchiveReader.swift` (state and intent), `ReaderPositioning.swift` (pure index/spread calculations), and `UIPageCollection.swift` (UIKit scrolling). Inspect all three before changing jumps, restore, double-page layout, or RTL behavior.
- Image loading and rendering cross `ImageService.swift`, `UIPageCell.swift`, and `PageImageV2.swift` (animated images, oversized-image downsampling, cell reuse); inspect them together before changing image behavior.
- Prefer narrow fixes; do not normalize unrelated legacy naming or release debt unless explicitly asked.
- Add user-facing strings to `Localizable.xcstrings` (never hard-code new English UI copy); check LANraragi's Weblate project for established terminology and adapt it to concise app copy.

## Reader, Cache & Tankoubon Invariants

- LANraragi page numbers are one-based; reader collection indices are zero-based and diverge further when split-page items are inserted. Resolve server-facing page numbers through `PageFeature.State.pageNumber` or `sourcePageNumber`, never collection indices.
- Preserve `ReaderNavigationSource` on jumps: initial restore and slider jumps are centered; chapter, tap, keyboard, and automatic navigation are edge-aligned.
- Chapter metadata follows LANraragi response -> `ArchiveItem.toc` -> `ArchiveCache.toc`. Keep it optional so older servers and existing cache rows remain valid.
- Opening a cached archive must stay strictly offline: never add network requests to recover missing optional metadata; leave unavailable UI hidden/disabled.
- Persisted cache-model changes require an additive GRDB migration in `AppDatabase.swift` and backward-compatible decoding. Never rewrite or rename a shipped migration.
- Tankoubon chapter navigation flattens real TOCs from contained archives: offset each one-based local page by the extracted page counts of preceding archives, ignore out-of-range entries, and add the archive title as a default chapter at its first page unless a valid manual chapter already starts there.
- Keep normal-sized static page images unmodified (including HEIC) and only downsample oversized images (choosing JPEG or PNG based on alpha), validate before writing atomically to the final cache path, and avoid reprocessing server-generated page thumbnails.
- Treat `TANK_`-prefixed IDs as Tankoubons via `isTankoubonArchiveId`: thumbnail, metadata, progress, update, and delete calls must use `/api/tankoubons/...` endpoints. Keep global Tankoubon progress/navigation separate from per-archive `sourceArchiveId` / `sourcePageNumber` downloads and lookup. Never write read-only inherited archive tags back to Tankoubon metadata.

## LANraragi API & Testing Conventions

- Keep request and response shapes aligned with upstream `https://github.com/Difegue/LANraragi/blob/dev/tools/openapi.yaml`. Always use explicit query-string encoding when the spec defines query parameters (including `POST` and `PUT`); do not rely on Alamofire's default encoding.
- Subclass `LANreaderTestCase` (not `XCTestCase`): it fails on any unstubbed network request and automatically restores `UserDefaults` and HTTP stubs. Use `configureTestServer()` instead of mutating `UserDefaults` directly to configure server URLs/keys, and call `allowRequestsWithoutStubs()` only when a test must hit the real URL loading system.
- Stub every request a network-backed test triggers (including follow-ups such as thumbnails), mark stub response closures `@Sendable` inside `@MainActor` tests (OHHTTPStubs invokes them on a networking thread), and give `TestStore`s waiting on stubbed requests an explicit timeout (the 1-second default flakes on CI).

## Verification & Quality

- Iterate with `./scripts/verify-changes [base-ref]`, which picks the quickest safe tier:
  - **Fast** (docs, templates, string catalogs): `./scripts/check-repo` (changed-line whitespace, JSON/xcstrings, plist/pbxproj, YAML syntax, shell syntax).
  - **Lint** (`.swiftlint.yml`): Fast checks plus strict SwiftLint.
  - **Full** (app, extension, tests, project, scripts, CI workflows, or unknown paths): `./scripts/verify` (Fast checks, strict SwiftLint, and iOS tests).
- Run `./scripts/verify` before handing off app, test, project, persistence, service, reader, image, or build changes; CI always runs `./scripts/verify`. Documentation-only changes do not require Xcode tests.
- Use Xcode MCP for fast local builds, focused tests, diagnostics, and simulator smoke checks (confirm scheme and destination first; delegate only simulator UI interactions to the `device-interaction` subagent while keeping session setup/teardown in the parent). Report Xcode MCP results separately from script/CI results. Never claim unrun checks passed; report skipped checks and gaps explicitly.
- Test real behavior entry paths, not only extracted helpers. Match evidence to risk:

| Risk surface | Required evidence |
| --- | --- |
| Reader/navigation | Focused reducer and positioning tests for relevant single/double, split-page, RTL, cached, and Tankoubon cases, plus the affected UIKit boundary |
| Image pipeline | Tests or a repeatable manual scenario covering animated images, sizing/downsampling, cell reuse, and cancellation |
| LANraragi API | Stubbed service tests proving HTTP method, path, query parameters, authorization header, and body encoding |
| Persistence/offline | Additive migration coverage, backward-compatible decoding, and proof that cached archives stay offline |
| Localized UI | Valid string catalog (`check-repo`), established terminology, and compilation of the consuming target |
| Project/CI/release | Structural checks plus the exact build, test, packaging, or workflow path affected |

- Durable knowledge: encode checkable rules in tests, lint, scripts, or CI first; add a concise rule to `AGENTS.md` only for reusable, non-obvious context executable checks cannot express. Formal decision records and postmortems are not required.

## Code Review

- Report only defects that can happen in real use: wrong behavior, silent data loss (dropped pages, cache entries, upload jobs, or settings), crashes, or broken builds/releases. Cite file, line, and concrete trigger (user action, device, or data), labeled `Important` or `Pre-existing`. Drop unlikely races, impossible states, or synthetic inputs.
- Check changes against the invariants above, plus: Cache Retry must re-download both missing and broken pages; keep the Save URL extension and deep-link format in sync; verify deep links and the lock screen still work on cold start.
- Skip style, naming, formatting, SwiftLint-enforced rules, `Localizable.xcstrings` key order, and unmeasured performance suggestions. Re-reviews cover only new commits; reconsider the approach if the same area needs a third round.

## Pull Requests

- Before creating or editing a PR, read `.github/pull_request_template.md`, preserve its exact headings, order, and checklist, replace placeholders with exact commands, outcomes, and behavior evidence, and read back the live PR body after publishing to confirm conformance.
- For changes to the shipped app (`LANreader/`, `Action/`, project build settings, or dependencies):
  - Increment `CURRENT_PROJECT_VERSION` by exactly 1 across all `LANreader` and `Action` build configurations in `LANreader.xcodeproj/project.pbxproj`, even if not explicitly requested.
  - Read the current `MARKETING_VERSION`, report it, and ask whether to bump it unless the user already specified; if bumped, update all `LANreader` and `Action` build configurations together and verify resolved values across every configuration.
- Do not bump `CURRENT_PROJECT_VERSION` or ask about `MARKETING_VERSION` for CI, script, test, or documentation-only changes.
