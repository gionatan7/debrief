---
name: debrief
description: Review repository changes in native Debrief through its CLI. A bare $debrief invocation explains all uncommitted changes with What/Why for every block, proposed commits, and real screenshots. Also use for explicit Debrief inspection, navigation, storage, and copy-prompt requests.
---

# Debrief

Use the `debrief` CLI as the control interface. Read `debrief help` for current commands and `debrief capabilities` for protocol limits. Debrief is a local review tool: proposed commits never stage, commit, or apply changes to the source repository.

## Default invocation

A bare `$debrief` requests a complete review of **all uncommitted changes** in the current repository, including staged, unstaged, and untracked changes reported by Git. Follow the review, screenshot, and validation flows below: explain What/Why for every changed block, group all blocks into coherent proposed commits, and attach real after screenshot evidence to every proposal. Save the package in Debrief's private storage. Use `combined` comparison without a paths filter.

Use the repository containing the chat's working directory unless the user identifies another target; the app's previous selection does not determine the target. If the working directory contains several repositories and the conversation does not identify one, ask which to review. If there are no uncommitted changes, report that and finish without creating an empty review.

An explicit action or narrower scope takes precedence over this default. For ordinary diff browsing, use the connect/inspect flow alone. Browsing works without agent metadata; missing metadata must not block or add warnings to ordinary diffs.

## Connect and inspect

1. Run `command -v debrief`, then `debrief status`. If missing, locate the user's Debrief app and use its `Contents/MacOS/debrief-cli`; Settings can install a CLI link and this skill into user-selected directories. Ask before global installation or changing machine configuration.
2. Launch explicitly with `debrief launch` (or `--app` with the known app path). Wait for `status.result.ready` to become true. A failed status check never launches the app implicitly.
3. Read `projects list` and `repositories list`. Open a requested folder with `projects open --directory /absolute/workspace`. Use IDs returned by the app, not guessed names. Explicitly select the project and repository with `projects select PROJECT_ID` and `repositories select REPOSITORY_ID`. Taskport import is optional.
4. Set the intended scope with `view set --comparison combined|staged|unstaged|baseline` (and `--baseline REF` if needed). Use `changes list` to inspect staged and unstaged rows separately. A list request with another repository or comparison does not change the GUI selection. Select the exact row with `changes select --repository REPOSITORY_ID --path RELATIVE_PATH --comparison staged|unstaged|baseline`. `view set` controls theme, layout, file tree, wrapping, context collapse, filtering, and comparison. `navigate next|previous` moves between changes.

App and CLI must share `DEBRIEF_DATA_DIR` if overridden. Use an absolute, private, visible directory outside distributable source. `DEBRIEF_IMPORT_TASKPORT=0` disables Taskport import for isolated runs. A permission error requires execution approval from the agent host; do not bypass its sandbox or rebuild the app to evade it.

## Prepare a review

1. Inspect the actual diff and verify the requested behavior before writing explanations. Preserve existing changes and their authorship. The default review includes all uncommitted changes regardless of authorship. For an explicitly narrower review, select files with an absolute `--paths-file` containing a JSON array of repository-relative paths. Capture includes every changed block in each selected file; it cannot silently omit unrelated blocks within that file. Disclose uncertain authorship or rationale.
2. Run `reviews capture --repository REPOSITORY_ID --title TITLE --mutation-id UUID`, choosing `--comparison combined|staged|unstaged|baseline` and `--baseline REF` where needed. Save the returned review ID and revision. Capture freezes the compared content; it does not freeze the running application.
3. Read all pages of `reviews files REVIEW_ID` and `reviews blocks REVIEW_ID`. Follow `nextOffset` until null. Read `reviews content REVIEW_ID --file-id FILE_ID --side before|after` when clipped block snippets are insufficient. Content and patch paging use byte offsets; concatenate decoded `base64` pages for exact text, since a page may divide a UTF-8 character.
4. Get `reviews template REVIEW_ID`. Fill its `result` object using the [review contract](references/review-contract.md). Create an ordered, coherent set of proposed commits. Give each a useful commit message and purpose, list its exact captured block IDs, and declare any dependencies on earlier proposals. Keep renames, additions, deletions, and mode changes together with all blocks for that file.
5. Explain **every** captured block with `kind`, `what`, and `why`. State the concrete behavior changed and the reason: the bug and trigger it fixes, the feature it adds, or the maintenance purpose. Use evidence from the code and checks. State uncertainty honestly instead of inventing intent. Do not repeat the commit message as every note.
6. Submit with `reviews submit --file /absolute/submission.json` (or `--file -` for small JSON on stdin). Submission replaces the complete proposal and explanation set, so retain entries you still need. Use the current `expectedRevision` and a fresh UUID `mutationID` for each new operation.
7. Run `reviews validate REVIEW_ID`. An incomplete review exits 1 while still returning structured results. Fix missing block coverage or replay errors before adding evidence. Obtain `proposalStates` and the capture `fingerprint` from validation.

## Add real screenshot evidence

Attach at least one actual **after screenshot for every proposed commit**. Use a browser, simulator, or native capture tool appropriate to the changed product. For backend-only changes, capture real relevant test or command output and say that in the caption. Report which checks ran and their outcome in the caption or explanation; these are agent-reported, not independently executed by Debrief.

- Use `scope: "proposal"` only when the depicted product was run with exactly that proposal's cumulative state. Its `stateID` is the proposal's `after` state from validation. A before image is optional and uses that proposal's `before` state. Build isolated states in a separate temporary checkout if needed; do not modify the user's index or working tree to manufacture them.
- When the screenshot shows the final workspace with several proposals applied, use `scope: "combined"`, `phase: "after"`, and the capture `fingerprint`. Say "Combined workspace" in its caption. The fingerprint covers captured files, not unrelated workspace changes; disclose relevant additional edits in the caption. Never present a combined screenshot as proof of an isolated proposal.
- Use real captures. Do not generate illustrative images or fabricate passing test output. Label any redaction or crop, and check visible content for private names, paths, credentials, or customer data before import. Debrief removes incidental image metadata, not sensitive pixels.
- Write an [evidence input](references/review-contract.md) and run `reviews attach --file /absolute/evidence.json`. Refresh `expectedRevision` after every successful mutation. The app imports the image into private local storage, so the original temporary capture can then be removed.
- Supply optional `blockIDs` only for blocks in that proposal whose behavior the screenshot directly demonstrates. These links show the image inside those comments; images without links stay in the Screenshots tab. Do not link every block merely because it belongs to the same proposal. Existing reviews need new explicit links before images appear in comments.
- Source-state matching is an agent-supplied claim, not screenshot authentication. Explain what the image demonstrates and any limits.

## Validate and present

Open the result with `reviews show REVIEW_ID`, then run `reviews validate REVIEW_ID` again. Completion requires every block assigned exactly once, every block explained, replayable ordered patches, current after evidence per proposal, and source content still matching the capture. Unsupported binary, oversized, or submodule changes remain explicitly incomplete; report the limitation instead of claiming validation passed.

Select an individual proposal or file with `reviews show REVIEW_ID --proposal PROPOSAL_ID --file-id FILE_ID`; `reviews focus REVIEW_ID --block-id BLOCK_ID` opens its explanation and scrolls to the block. The UI displays captured or exact proposal diffs, clickable block notes, and evidence. `reviews proposal` returns a full commit message; `reviews patch` exports its patch in byte pages without applying it. `reviews evidence` returns the imported image path.

The collapsible explanation panel follows the diff's scrolling position and shows one block at a time; markers also open the same content on hover. `reviews next-comment|previous-comment` navigates across files within the selected proposal or whole review and scrolls the diff. `view set --review-tab diff|screenshots --comments true|false` controls the review tab and panel. The Screenshots tab displays images with in-app zoom. Validation details are available through Validate and the CLI.

If source files changed, capture a new review and update the notes/evidence against its IDs. Do not relabel stale evidence as current. If a request times out, its outcome is unknown: inspect `operations status --mutation-id UUID` or the review revision. Retry only the identical request with the same UUID. Reusing a mutation ID with different content fails.

Keep captures, notes, screenshots, absolute paths, and private project identifiers out of source control and release bundles. Use fictional examples in public source and safe, behavior-focused proposed commit messages. Do not create real commits, publish, or install globally unless the user requests those actions. Remove temporary submission files, isolated checkouts, and original captures when finished, retaining the app's private imported review data.

## Storage and retention

`storage status` reports the app-owned storage directory, image/text byte counts and retention. `storage reviews` pages per-review usage. Imported images, captions, notes and snapshots live in Debrief's private data directory, not the source repository.

Images and text have separate retention: `storage retention --images 30 --text never` keeps text indefinitely and removes imported images after 30 days. Either option accepts `never` or 1–36500 days. Both default to manual. Changes apply immediately, then at launch and hourly while the app is open. Image age starts at import; text age starts at capture. Text includes proposed commits, What/Why notes, captions and file snapshots; its expiration removes the complete review including any remaining images. Purged images retain their captions and are labelled purged; they no longer satisfy screenshot validation.

For a user-requested manual purge, first preview `storage purge --scope images|text` with exactly one selector: `--review REVIEW_ID`, `--repository REPOSITORY_ID`, or `--all true`. Optionally filter by `--older-than DAYS`. Inspect counts/bytes, then execute the same request with `--confirm true --plan-id PREVIEW_PLAN_ID`. `storage cleanup` previews only what the saved retention rules select; execution uses the same confirmation flags. A changed plan must be previewed again. Purging source repository files is never part of these commands. The agent must not choose a retention period or purge existing reviews unless the user asks.

## Copy prompts for iteration

The app's Copy as prompt menu copies the current file or all displayed changes. In Reviews it also supports a selected block, and a whole proposal or review. Block rows have their own copy button. Normal diffs need no agent metadata.

For CLI use, `context prepare --scope file|block|changes|review` freezes the selected view's prompt; `review` includes the whole review even when one proposal is selected, and block scope requires a review and optionally `--block-id BLOCK_ID`. Read it with `context read CONTEXT_ID` using byte pagination, or copy it with `context copy CONTEXT_ID`. Preparing another context replaces the previous one. A prompt includes diffs, relevant proposed commits and existing What/Why claims, plus screenshot captions; image pixels are not embedded. Prompts omit absolute workspace paths from their generated headers, preserve staged/unstaged distinctions, and explicitly report truncation at 512 KiB (64 KiB per file diff). Review text itself may contain private information: inspect the prompt before choosing to paste it into another service. Copying does not send it anywhere.
