# Review input contract (version 1)

Commands print `{ "ok": true, "result": ... }` or `{ "ok": false, "error": "...", "code": "..." }`. Submit the result object from `reviews template`, not the outer response wrapper. Exit codes: 0 success, 1 operation failure or incomplete validation, 2 usage or connection failure.

## Submission

```json
{
  "version": 1,
  "reviewID": "CAPTURED_REVIEW_ID",
  "expectedRevision": 1,
  "mutationID": "NEW_UUID",
  "proposals": [
    {
      "id": "fix-empty-selection",
      "message": "fix: keep the file list usable after clearing selection\n\nRestore focus to the list when its selected file disappears.",
      "purpose": "Allow keyboard navigation to continue after a refresh removes a file.",
      "blockIDs": ["CAPTURED_BLOCK_ID"],
      "dependsOn": []
    }
  ],
  "explanations": [
    {
      "blockID": "CAPTURED_BLOCK_ID",
      "kind": "bug",
      "what": "Return focus to the file list when refreshing removes its selected row.",
      "why": "The deleted row previously retained focus, so arrow keys no longer selected a visible file."
    }
  ]
}
```

IDs are opaque values returned by capture/files/blocks. Proposal IDs are agent-chosen, unique, 1–80 ASCII letters, digits, hyphens, or underscores. Up to 256 proposals. Each has nonempty `message` (8 KiB maximum), `purpose` (4 KiB maximum), nonempty `blockIDs`, and `dependsOn` containing only IDs of earlier proposals. A block may belong to only one proposal. Structural changes keep all file blocks in the same proposal. Submission may be incomplete while being authored; validation reports missing coverage.

Every explanation names a unique captured `blockID`. `kind` is `bug`, `feature`, `refactor`, `test`, `docs`, `formatting`, or `other`; `what` and `why` are nonempty text, up to 4 KiB each. The full set replaces earlier explanations. Changed block boundaries follow Git's zero-context hunks; mode-only, empty-file, binary, and similar changes receive a file-level block.

## Screenshot attachment

```json
{
  "reviewID": "CAPTURED_REVIEW_ID",
  "expectedRevision": 2,
  "mutationID": "NEW_UUID",
  "proposalID": "fix-empty-selection",
  "blockIDs": ["CAPTURED_BLOCK_ID"],
  "path": "/absolute/evidence/after.png",
  "caption": "After refreshing a deleted file, keyboard navigation selects the next visible row. Combined workspace.",
  "stateID": "CAPTURE_FINGERPRINT_FROM_VALIDATE",
  "scope": "combined",
  "phase": "after",
  "capturedAt": "2026-01-01T12:00:00Z"
}
```

`capturedAt` is optional agent-reported metadata. `scope` is `proposal` or `combined`; `phase` is `before` or `after` (combined supports after only). Proposal state IDs come from `validate.result.proposalStates`; combined uses `validate.result.fingerprint`. Caption is required (4 KiB maximum). Import accepts a single PNG/JPEG image up to 20 MiB and 16 megapixels. It re-encodes pixels into PNG without incidental source metadata; imported images are capped at 32 MiB each and 256 MiB per review, with at most 1024 images.

Optional `blockIDs` explicitly links the image to the comments it demonstrates. IDs must be unique and belong to this proposal. Omit the field or use an empty array for gallery-only evidence. The app does not infer links from proposal membership, paths, or captions. Link only directly relevant blocks, describing the connection in the caption. Older attachments without links remain visible in the Screenshots tab. Block-specific copied prompts include only captions linked to that block.

## Consistency and limits

Capture is limited to 512 files, 64 MiB captured text, and 16,384 blocks. Individual previews follow the app's 2 MiB file limit. Supply a smaller path set when needed. Unsupported previews cannot pass patch validation automatically.

Both mutating inputs require a UUID `mutationID` and current `expectedRevision`. Successful writes increment revision atomically. A repeated identical mutation returns the current record without reapplying it, even after an app restart; a different payload with that ID fails. Idempotency stores up to 4096 mutations per review. Capture also requires a UUID, bound to its original request.

Lists default to 32 items and support up to 128. Content and patch pages default to 65,536 bytes and support up to 131,072. Follow `nextOffset`; decode and concatenate `base64` for exact bytes. Messages are bounded to 1 MiB. JSON input files may be up to 8 MiB; stdin submissions must stay under 1 MiB including protocol overhead. CLI paths for imports and installations must be absolute.

Validation reports `complete`, `sourceState` (`matches`, `stale`, `unverified`, or `unavailable`), `sequence`, missing coverage counts and first 128 IDs, `proposalsMissingScreenshots`, `proposalStates`, and `evidenceStatus`. List blocks to inspect larger missing sets. `patches_apply_in_order` means Git accepted the patches in a temporary captured tree; it does not claim compilation, tests, screenshot authenticity, or compatibility with unrelated repository files.

## Storage and copied context

Evidence adds an app-generated optional `importedAt` timestamp. Image purging sets `purgedAt` and removes pixels while retaining its caption and other metadata. Validation reports `purged`; these images do not satisfy screenshot completeness. Text purging removes the complete review. Both retention categories default to never. Days are elapsed 24-hour periods from image import or review capture, not from last viewing.

Purge/cleanup previews return `planID`, review/image counts, estimated logical bytes, pending-deletion count and up to 128 review IDs. Execution requires `--confirm true --plan-id ID`; changed targets require another preview. Partial failures return `ok:false`, `code:cleanup_incomplete`, and a result containing removed IDs/counts and `errors`. Retention updates may already be saved when cleanup fails: inspect `storage retention` and `storage status` before retrying. Pending deletion directories represent already committed purges and are retried at startup.

`context prepare` returns `contextID`, `scope`, `fileCount`, `totalBytes` and `truncated`. `context read` returns exact base64 byte pages using the normal content contract. The prepared prompt remains stable across pages until another prepare, a text purge, or app exit. `context copy` puts it on the local clipboard. It does not send data to any service. Image pixels are not included; captions may still contain private information.
