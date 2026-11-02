---
name: debrief
description: Open requested Git comparisons in Debrief or progressively explain this chat's uncommitted changes, reusing commit plans through staging and post-commit archival.
---

# Debrief

Use the `debrief` CLI. A bare invocation reviews this chat's owned uncommitted work in its repository, leaving code/index untouched. Open the scoped diff first; then publish proposals and What/Why notes for every owned block. Retain the latest review ID/revision, repository, and owned scope in chat across later commits.

## Open a comparison

For a navigation request such as `$debrief since commit abc123`, open the requested comparison directly. Generate annotations only when requested; the bare invocation keeps the review workflow below. Resolve the requested worktree (default this chat's Git root), launch Debrief if needed, and select that exact checkout with `worktrees select ROOT`; use `repositories open --directory ROOT` if it is unregistered. Request execution approval for sandbox connection errors.

“Since commit” uses an exact base, including that commit's contents on the left and current `HEAD` on the right:

```sh
debrief view set --browse changes --comparison baseline --baseline REF --include-uncommitted false
```

Use `--include-uncommitted true` when working changes are requested. For a specific file, follow with `changes select --repository ROOT --path PATH --comparison baseline --baseline REF --include-uncommitted false` (or `true`, preserving the chosen endpoint). Success must report the requested comparison/base; a missing file is an error, not a reason to change comparisons. No review capture is needed for navigation.

Links use the same parameters: `debrief://open?worktree=ENCODED_ROOT&comparison=baseline&baseline=ENCODED_REF&include-uncommitted=false`, optionally `&file=ENCODED_RELATIVE_PATH`. Percent-encode query values. Prefer a full commit SHA for a stable base; refs such as `HEAD~3` move with history. For branch changes from a common ancestor, use `comparison=branch` and a branch ref as `baseline`. Chat clients may restrict custom URL schemes; CLI navigation remains available.

## Open first

When staging and Debrief are requested together (`$stage $debrief` or `stage and $debrief`), finish staging and show its proposal first, then use comparison `staged`. Also default to `staged` when the immediately preceding response presented this chat's still-pending staged proposal. Otherwise use `combined`. An explicit comparison request takes precedence. Scope follows the current proposal, not unrelated staged work or later planned entries.

1. Establish ownership from known edits/pre-edit snapshots, not filenames/status/app selection. Reuse any commit plan; in staged context, reuse its current staged paths/hunks and exact messages, reconciling changed staging before reusing the proposal. Ask for missing scope. Whole-repository capture requires explicit user scope (`--all true`). With no owned work in the selected comparison, finish known post-commit archival and stop without capturing.
2. Resolve Git root/session identity (`CODEX_THREAD_ID` on Codex). Read `debrief status` and `reviews list --repository ROOT --thread THREAD_ID --limit 128`; reuse this chat's ongoing titled review for the selected comparison. Switching comparison requires a new capture; update retains its source comparison. Launch if needed; request execution approval for sandbox connection errors. Consult help only for unfamiliar commands.
3. Write owned repository-relative paths as a temporary JSON array outside source control. Capture with `reviews capture --repository ROOT --title TITLE --thread THREAD_ID --comparison SCOPE --paths-file FILE --mutation-id UUID --show true`, using the selected `staged` or `combined` scope. For ongoing work in the same comparison, use `reviews update REVIEW_ID --expected-revision N --paths-file FILE --mutation-id UUID --show true`, adding new paths and dropping committed ones.
4. For mixed-ownership files, capture/update with `--show false`, identify owned blocks, then `reviews scope REVIEW_ID --expected-revision N --blocks-file FILE --mutation-id UUID --show true`. The file contains a nonempty JSON array of owned block IDs. Keep all blocks of structural changes together; disclose inseparable ownership conflicts. Show only the final owned scope.

Use returned replacement snapshot IDs/revisions afterward. Tell the user the diff is open and continue preparing it.

## Repositories and worktrees

The app lists **Repositories**, grouping checkouts by their shared Git metadata. A repository with multiple worktrees shows indented checkout rows; its header menu switches worktrees. Repositories with identical names remain separate when they have different Git metadata.

- `repositories list` returns paginated repository IDs, names, primary locations, and nested worktrees. `repositories select REPOSITORY_ID` opens its last selected checkout.
- `worktrees list --repository REPOSITORY_ID` refreshes checkout metadata; `worktrees select WORKTREE_ID` opens an exact checkout. A worktree ID is its absolute checkout path. Selection never creates, removes, or changes Git worktrees.
- `repositories open --directory PATH` registers repositories at a location; `repositories import --file FILE` accepts a JSON array of `{ "directory": "/absolute/repository" }` entries. `repositories reload` refreshes the catalog.
- `repositories organize`, `repositories group`, and `groups` manage independent ordering and groups. `repositories update ID --directory PATH` updates a saved location; `repositories remove ID` unregisters the repository and its worktree rows, keeping repository files and review data.
- `navigate repositories` returns to the full list. `status` / `view get` distinguish `repositoryID` (shared repository) from `worktreeID` (selected checkout), and report `repositoriesVisible`.

For review commands, `--repository ROOT` remains the absolute **worktree root being reviewed**, resolved from the current chat's Git checkout. Do not substitute another worktree or the shared repository ID. The old `projects` commands and `--project` selectors have been removed.

## Publish progressively

Read [the contract](references/review-contract.md) when constructing submissions. Reuse known rationale and valid checks.

- Fetch `reviews blocks REVIEW_ID --summary true --limit 128` to map the shared plan to block IDs. Publish exact proposal messages first with `explanations: []`; group logically only when no plan exists.
- Fetch unexplained snippets with `reviews blocks REVIEW_ID --unexplained true --limit 16`, optionally by file. Use full `reviews content` only when clipping hides needed context. Publish useful batches as ready, starting with the displayed file when practical: `merge: true`, `proposals: []`, and new explanations. Repeat unexplained queries at offset zero as coverage advances.
- Preserve unchanged notes/assignments. Changed or ambiguous blocks need fresh What/Why; changed proposals need complete block lists. Every owned block must ultimately have both a proposal and specific notes.
- Finish once with `reviews validate REVIEW_ID`. Fix coverage/replay failures or disclose unsupported changes. Successful CLI responses suffice; repeated opening, GUI confirmation, tests/builds solely for review, and screenshots are unnecessary.

One coordinator serializes capture/update/scope/annotation mutations using latest revisions and fresh UUIDs. For unknown outcomes, query `operations status --mutation-id UUID`; retry only the identical request with that same UUID.

## Shared plan

Debrief, `$stage`, and `$commit` reuse one ordered plan in chat: repository, exact messages, dependencies, owned paths/hunks, and current block mappings. Retain enough scope for staging without regrouping. Requested staging uses the installed `$stage` skill; opening Debrief alone grants no staging/commit authorization.

Keep staged/planned status, helper snapshots, checks, and approval in the Git workflow. Debrief's combined diff may include unstaged work; its IDs/fingerprint/replay do not verify the staged snapshot or replace Git approval. Only use supported review metadata.

Staging unchanged contents needs no recapture when the review already uses the requested comparison. Reconcile code/grouping changes incrementally. Annotation/optional screenshot work adds no Git commit prerequisite and must not delay the staged preview; required task checks still apply. Continue during the active turn only.

## After committing reviewed work

The committing agent must reconcile this chat's review after actual commits, including later `$stage`/`$commit` approvals and partial batch successes. Retain successful hashes and their proposal scope across metadata errors. Keep remaining reviewed work active and update its scope.

When all reviewed work is committed, archive the known latest review with `reviews archive REVIEW_ID --expected-revision N --commits SHA1,SHA2`. Approval, staging, or failed commits alone do not qualify. Reconcile stale revisions before retrying; avoid recapture/validation/screenshots solely to archive. Report metadata errors separately, preserving successful commits; never retry/undo Git to repair metadata or archive another chat's work.

Archive retains history/images. Restore explicitly selected inactive reviews before editing; Discard requires a user request. A new task normally gets a new review.

## Optional evidence and storage

For useful visible product UI evidence, requested screenshots, or large-review delegation, read [evidence and workers](references/evidence.md). Screenshots are optional; keep review data/private paths outside source control and release bundles.

Remove temporary JSON/images after successful submission/import. For storage, retention, purge, or copied-context operations, read the contract's relevant section first. Purge/retention changes require user request; ask before global installation or machine configuration.
