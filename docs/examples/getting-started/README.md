# getting-started — example lebop plan

A minimal three-issue plan that demonstrates the major plan features:

- A project (`_project.md`) with metadata + body
- Issues with `priority` (integer `0..4`), `estimate`, `labels`
- A `blocks` / `blocked_by` link pair
- A `parent:` sub-issue relationship
- A `related:` cross-link

## How to run it

```sh
# 1. Copy the template out of docs/examples before applying.
mkdir -p plans
rm -rf plans/getting-started-demo
cp -R docs/examples/getting-started plans/getting-started-demo
plan_dir=plans/getting-started-demo

# 2. Edit "$plan_dir/_project.md" and set `team:` to your Linear team key
#    (run `lebop teams` to list keys).

# (Optional) The three issue files include a `labels: [type:feature]` line
# as an example. If your workspace doesn't have that label, either:
#   - create one first:  lebop label create type:feature --team YOUR-TEAM
#   - or delete the `labels:` line from each issue file before running.

# 3. Validate the plan (no Linear writes; parses, checks refs, computes topo order).
lebop plan validate "$plan_dir"

# 4. Apply for real (requires --yes). Creates the project + 3 issues + relations in Linear,
#    then writes `linear_id:` into each frontmatter.
lebop plan apply "$plan_dir" --yes

# 5. Re-apply skips issues that already have `linear_id:` written back.
lebop plan apply "$plan_dir" --yes
```

`docs/examples/getting-started` is a read-only template. Commit the `linear_id:` writeback immediately so teammates do not create duplicate issues.

## Cleanup

To clean up the issues this plan created in Linear:

```sh
# Lists the linear_ids written back into the plan files
grep linear_id plans/getting-started-demo/*.md

# Archive each issue (reversible from the Linear UI)
lebop archive TEAM-42 --yes
lebop archive TEAM-43 --yes
lebop archive TEAM-44 --yes
```

## See also

- [`docs/v2-architecture.md`](../../v2-architecture.md) — v0.2.0 architecture & contracts
- `lebop plan --help` — CLI surface
