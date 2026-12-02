# LANreader Agent Guide

## Commands & CI

- Prefer repo scripts over raw `xcodebuild`: iterate with `./scripts/verify-changes [base-ref]` and run `./scripts/verify` before handing off app, test, project, persistence, service, reader, image, or build changes (documentation-only changes do not require Xcode tests). Set `LANREADER_USE_LOCAL_XCODE_ENV=1` only when you want repo-local caches under `.codex/`.
- Use Xcode MCP for fast local builds, focused tests, diagnostics, and simulator smoke checks (confirm scheme and destination first; delegate only simulator UI interactions to the `device-interaction` subagent while keeping session setup/teardown in the parent). Report Xcode MCP results separately from script/CI results.
- Branch protection and manual releases (`<MARKETING_VERSION>-<CURRENT_PROJECT_VERSION>`, which do not rerun tests) require the CI check name `verify (platform=iOS Simulator,OS=27.2,name=iPad Pro 11-inch (M5))`; preserve it when editing CI.

## Architecture & UI

- `UIArchiveList.swift`, `UIPageCollection.swift`, and their cells/controllers intentionally use `UICollectionView` to avoid poor performance seen with pure SwiftUI `LazyVStack`/`LazyHStack`. Do not replace them with pure SwiftUI containers unless explicitly requested and performance is re-validated. Inspect the SwiftUI layer and UIKit controller/cell together when changing reader, archive-grid, or cache-list behavior.
- Inspect `ArchiveReader.swift` (state/intent), `ReaderPositioning.swift` (index/spread math), and `UIPageCollection.swift` (UIKit scrolling) together before changing jumps, restore, double-page layout, or RTL behavior.
- Inspect `ImageService.swift`, `UIPageCell.swift`, and `PageImageV2.swift` together before changing animated images, oversized-image downsampling, or cell reuse.
- Put user-facing strings in `Localizable.xcstrings` (never hard-code new English UI copy); check LANraragi's Weblate project for established terminology and adapt it to concise app copy.

## Invariants

- LANraragi page numbers are one-based; reader collection indices are zero-based and diverge further when split-page items are inserted. Resolve server-facing page numbers through `PageFeature.State.pageNumber` or `sourcePageNumber`, never collection indices.
- Preserve `ReaderNavigationSource` on jumps: initial restore and slider jumps are centered; chapter, tap, keyboard, and automatic navigation are edge-aligned.
- Keep `ArchiveItem.toc` / `ArchiveCache.toc` optional so older servers and existing cache rows remain valid. Opening a cached archive must stay strictly offline: never add network requests to recover missing optional metadata.
- Persisted cache-model changes require an additive GRDB migration in `AppDatabase.swift` and backward-compatible decoding; never rewrite or rename a shipped migration.
- Cache Retry must re-download both missing and broken pages.
- Keep normal-sized static page images unmodified (including HEIC), only downsample oversized images (JPEG or PNG based on alpha), validate before writing atomically to the final cache path, and avoid reprocessing server-generated page thumbnails.
- Treat `TANK_`-prefixed IDs as Tankoubons via `isTankoubonArchiveId`: thumbnail, metadata, progress, update, and delete calls must hit `/api/tankoubons/...`. Keep global Tankoubon progress/navigation separate from per-archive `sourceArchiveId` / `sourcePageNumber` downloads and lookup, and never write read-only inherited archive tags back to Tankoubon metadata.
- Keep the Save URL extension (`Action/`) and deep-link format in sync, and verify deep links and the lock screen still work on cold start.
- Keep request/response shapes aligned with upstream `https://github.com/Difegue/LANraragi/blob/dev/tools/openapi.yaml`. Always use explicit query-string encoding when the spec defines query parameters (including `POST` and `PUT`), never Alamofire's default encoding.

## Testing

- Subclass `LANreaderTestCase` (not `XCTestCase`); it fails on unstubbed network requests and restores `UserDefaults` and HTTP stubs automatically. Use `configureTestServer()` instead of mutating `UserDefaults` directly, and call `allowRequestsWithoutStubs()` only when a test must hit the real URL loading system.
- Stub every request a network-backed test triggers (including follow-ups like thumbnails), mark stub response closures `@Sendable` inside `@MainActor` tests, and give `TestStore`s waiting on stubbed requests an explicit timeout (the 1-second default flakes on CI).
- Test real behavior entry paths (including affected UIKit boundaries and full API request contracts), not only extracted helpers.

## Pull Requests

- Before creating or editing a PR, read `.github/pull_request_template.md`, preserve its exact headings, order, and checklist with concrete commands/outcomes/evidence, and read back the live PR body after publishing to confirm conformance.
- For changes to the shipped app (`LANreader/`, `Action/`, build settings, or dependencies): increment `CURRENT_PROJECT_VERSION` by 1 across all `LANreader` and `Action` build configurations in `LANreader.xcodeproj/project.pbxproj`, and read current `MARKETING_VERSION` to ask whether to bump it (unless already specified; if bumped, update all configurations across both targets and verify resolved values). Do not bump either for CI, script, test, or documentation-only changes.
