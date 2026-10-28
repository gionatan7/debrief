# UI evidence and workers

Capture a few representative states only for useful visible product UI changes or requested screenshots. Reuse suitable captures and an already running product or its approved launch workflow. Screenshot work starts after the diff opens and does not block explanations. Do not build isolated proposal states or launch infrastructure for review decoration.

Never use screenshots of source, diffs, terminal output, logs, test results, or text pages as substitute product evidence. Actual UI containing text is fine. Inspect pixels for private information and link images only to blocks directly demonstrated.

For actual workspace captures, use `scope: "combined"`, `phase: "after"`, the validation fingerprint, and an honest “Combined workspace” caption disclosing relevant outside changes. Exact proposal-state images use validation's state IDs without altering source/index. Read the [contract's screenshot section](review-contract.md#screenshot-attachment) for the submission schema.

For large reviews, assign independent file groups to explanation workers with their blocks, relevant code, and known rationale. When UI evidence helps, a focused screenshot worker (Terra 6.1 where available) can capture specified states while notes are published. Give explicit ownership and compact context, not the full chat. Workers return notes/image paths/captions; only the coordinator mutates proposals/revisions. Avoid delegation overhead for small reviews.

The app imports image pixels. Remove temporary originals after successful import.
