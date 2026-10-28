---
name: debrief
description: Open this chat’s uncommitted changes in native Debrief immediately, then progressively add proposed commits and What/Why notes for every owned block. Reuse stage plans and update the same titled review. Screenshots are optional evidence of visible product UI changes.
---

# Debrief

Control Debrief through the `debrief` CLI. A bare `$debrief` reviews **uncommitted work authored in this chat**, in its working repository. Proposed commits never stage, commit, or apply changes. Keep this review's latest ID, revision, repository, and owned scope in chat context: its lifecycle continues through later commits.

## Open first

Open a correctly scoped diff **before authoring explanations, gathering screenshots, or validating**. Tell the user it is open, then continue adding metadata until every owned block has a What/Why note and a proposal.

1. Reuse known edits, pre-edit snapshots, and any pending `$stage` plan. Its exact messages, order, paths, and hunk assignments are the starting proposals; reconcile only subsequent edits. Leave the index untouched. Filenames, Git status, and app selection alone do not establish ownership. Exclude other chats’ work. Ask for missing scope when ownership cannot be established. If there is no owned uncommitted work, finish any known post-commit archival below, then stop without an empty capture. Whole-repository scope requires the user to request it (`--all true`).
2. Resolve the Git root and current session identity (`CODEX_THREAD_ID` on Codex; capture/update supply it automatically). Read `debrief status` and `reviews list --repository ROOT --thread THREAD_ID --limit 128`. Launch if needed; request execution approval for sandbox connection errors. Reuse this chat’s ongoing titled review. Read help only for unfamiliar commands; project catalog discovery is unnecessary.
3. Write a temporary JSON array of owned repository-relative paths outside source control. Use `reviews capture --repository ROOT --title TITLE --thread THREAD_ID --comparison combined --paths-file FILE --mutation-id UUID --show true`. For ongoing work, use `reviews update REVIEW_ID --expected-revision N --paths-file FILE --mutation-id UUID --show true`. Include new paths and drop committed ones. Use the returned **new snapshot ID and revision** afterward; history and unambiguous unchanged metadata survive updates.

For mixed-ownership files, capture/update with **`--show false`**, inspect relevant blocks against known edits, and call `reviews scope REVIEW_ID --expected-revision N --blocks-file FILE --mutation-id UUID --show true` with owned block IDs as a JSON array. A path filter includes every changed hunk. Keep additions/deletions/renames/mode changes intact; explain ownership conflicts instead of mixing authors’ work. Empty scope never means all changes. Open only the final owned scope.

## Publish progressively

Read [the input contract](references/review-contract.md) when constructing submissions. Reuse code knowledge and sufficient checks from this chat; do not repeat implementation investigation, tests, or builds solely for review preparation.

- **Proposals first.** `reviews blocks REVIEW_ID --summary true --limit 128` returns IDs, paths, and ranges without code or old notes. Map the existing stage plan to these IDs and publish its exact messages with `explanations: []`. If no plan exists, group by logical change. Preserve messages unless the code changed; a plan may include both staged and unstaged proposals.
- **Notes in batches.** Fetch needed snippets, typically `reviews blocks REVIEW_ID --unexplained true --limit 16`, optionally by `--file-id`. Read full `reviews content` only for insufficient clipped snippets. Submit useful batches as ready (roughly 8–16 blocks or a small coherent file), starting with the displayed file when practical. Use `merge: true`, `proposals: []`, and only new explanations. Do not accumulate the whole review in a giant payload. Reading unexplained blocks repeatedly at offset zero advances as notes are submitted.
- **Incremental updates.** Retain existing assignments and notes. Replace proposals only when membership/messages change, supplying their complete block lists. Changed or ambiguous blocks need fresh explanations. Every block ultimately needs specific What/Why, even when blocks share one purpose.
- **Finish with `reviews validate REVIEW_ID`.** Fix coverage/replay failures or disclose unsupported changes. The review is already open: avoid reopening, validating every batch, or GUI confirmation. Successful CLI responses suffice. Screenshot absence is not a failure.

Capture and annotation mutations need the latest revision and a fresh UUID. After unknown outcomes, query `operations status --mutation-id UUID`; retry only the identical request with the same UUID. One coordinator submits all mutations in order.

## Shared stage and commit plan

Debrief, `$stage`, and `$commit` reuse one ordered plan in this chat. Retain each proposal's repository, exact message, dependencies, and owned paths/hunks, mapped to the latest Debrief block IDs. When Debrief originates the proposals, retain enough scope detail for a later `$stage` invocation to reuse them without regrouping or repeating investigation. Staged/planned status, required validation, helper snapshots, and approval belong to the chat's Git workflow; publish only supported review metadata to Debrief.

When the user requests staging, hand the existing plan to the installed `$stage` skill. Debrief itself leaves the index untouched. Staging unchanged contents alone needs no combined-diff recapture. Reconcile subsequent code or proposal changes incrementally, preserving valid messages and notes. Opening Debrief alone does not activate staging or committing.

The combined review can contain both staged and unstaged work. Its proposal IDs, source fingerprint, and replay validation do not substitute for the stage helper's exact staged snapshot or verify a differing staged version. Clear approval in chat applies only to the Git proposals actually displayed for approval. Annotations and optional screenshots do not add Git commit prerequisites; required task checks still apply. Continue review preparation during the active turn, without delaying the first staged preview or promising work after the turn ends.

## After committing reviewed work

If this chat used Debrief and later creates actual Git commits covering that review, **the committing agent must archive the review** once all its reviewed changes are committed. This obligation also applies to later `$commit` / `$stage` approvals in this chat. A proposed message, staging, user approval alone, or a failed commit does not qualify.

Use the known review and actual successful commit hashes, including successes before a later batch failure. Retain these receipts and their proposal scope in chat across partial commits or metadata errors. Reconcile the owned scope against remaining uncommitted work; never archive another chat's review or hide remaining proposals after only a partial commit. Keep a partially committed review active, updating its scope as needed. When all reviewed work is committed, run `reviews archive REVIEW_ID --expected-revision N --commits SHA1,SHA2`. The CLI supplies `CODEX_THREAD_ID`; hashes are verified in that repository's current history. A changed snapshot/revision requires reconciliation before retrying. Do not recapture, validate, or take screenshots solely to archive. Report archive failure separately from a successful Git commit; never retry or undo the commit to fix review metadata.

Archive and Discard retain the entire group and its screenshots in Settings → Reviews; `reviews restore REVIEW_ID` reactivates it. These state commands are idempotent and need no mutation UUID. Discard is for unwanted reviews when the user requests it, not the normal post-commit action. `reviews list` defaults to active groups; use `--state archived|discarded|all` to find inactive ones. Restore an explicitly chosen inactive review before editing it. A new task after completion normally gets a new titled review.

## Optional UI screenshots and workers

Capture screenshots only when they help quickly verify a **visible product UI change**, or when requested. Reuse suitable captures from this chat. Skip nonvisual changes. **Never screenshot source code, diffs, terminal output, logs, test results, or text pages as substitute evidence.** Actual UI containing text is fine when demonstrating visual behavior. Images are never required per proposal or block.

Choose a few representative UI states. Use an already running product or its approved launch workflow; do not build isolated proposal states or launch infrastructure for review decoration. Screenshot work starts after the diff is open and does not block explanations. Inspect pixels for private information. Link images to blocks only where directly demonstrated. For actual workspace captures, use `scope: "combined"`, `phase: "after"`, the capture fingerprint, and an honest “Combined workspace” caption disclosing relevant outside changes. Exact proposal-state images use validation’s state IDs without altering source/index.

For large reviews, narrow explanation workers can handle independent file groups using only their blocks, relevant code, and known rationale. When UI evidence is useful, a focused screenshot worker (Terra 6.1 where available) can capture specified product states while notes are published. Give workers explicit ownership and compact context, not the full chat. Workers return notes or image paths/captions; only the coordinator assigns proposals and writes revisions. Avoid delegation overhead for small reviews and rediscovery of known stage plans.

## Browsing and storage

Ordinary diffs work without metadata. Reviews contain collapsible proposed commits and their files; menus expose history, Archive, and Discard. `reviews list --all true --state all` and Settings → Reviews show the full library. Use `projects`, `repositories`, `view`, and `reviews show|focus` for navigation.

The app imports image pixels into private storage. Remove temporary originals/input JSON after successful import/submission. Keep review data, private paths, and project identifiers out of source control and release bundles. Use `storage` for separate image/text retention and purge previews; read the contract before deletion. Never purge or choose retention without a user request. `context prepare|read|copy` creates a local prompt without transmitting it. Ask before global installation or machine configuration changes.
