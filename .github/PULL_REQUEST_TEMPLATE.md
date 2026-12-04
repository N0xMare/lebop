## Summary

<!-- One paragraph: what changed and why. Link relevant docs (`docs/v2-architecture.md` / `docs/spec.md`) if this touches contracts. -->

## Changes

<!-- Bullet list of behavior changes. Mention CLI / MCP / Cloudflare DO surface if affected. -->

-

## Test plan

<!-- What you ran locally and what you observed. -->

- [ ] `zig fmt --check build.zig build.zig.zon src tests`
- [ ] `zig build test --summary all`
- [ ] `zig build -Doptimize=small` and `zig build wasm-opt`
- [ ] `zig build e2e -Doptimize=small`
- [ ] `actionlint .github/workflows/*.yml` (if workflows changed)
- [ ] `cd cloudflare && bun run test:wasm && bun run test:workerd` (if core/WASM/Cloudflare changed)
- [ ] Live sandbox E2E run if Linear GraphQL or publish/plan flows changed (`zig build e2e -Doptimize=small -- --live`)

## Notes for reviewers

<!-- Anything non-obvious: API quirks discovered, deferred follow-ups,
open questions. Delete this section if there's nothing to add. -->
