import Foundation

public enum CLIArguments {
    public static let help = """
    Debrief — native repository review and agent control (JSON output)

    debrief status | capabilities | launch [--app PATH] | quit | restart [--app PATH]
    debrief repositories list [--offset N] [--limit N]
    debrief repositories reload | open --directory PATH | select REPOSITORY_ID
    debrief repositories import --file REPOSITORIES_JSON
    debrief repositories update REPOSITORY_ID --directory PATH
    debrief repositories remove REPOSITORY_ID
    debrief repositories organize [--sort manual|name|recent] [--grouped true|false]
    debrief repositories group REPOSITORY_ID --group GROUP_ID|none
    debrief worktrees list [--repository REPOSITORY_ID] [--offset N] [--limit N]
    debrief worktrees select WORKTREE_ID
    debrief groups list | add --name NAME | rename GROUP_ID --name NAME | remove GROUP_ID
    debrief changes list [--repository REPOSITORY_ID] [--comparison combined|staged|unstaged|baseline|branch] [--baseline REF] [--include-uncommitted true|false] [--offset N] [--limit N]
    debrief changes select --path PATH [--repository REPOSITORY_ID] [--comparison staged|unstaged|baseline|branch] [--baseline REF] [--include-uncommitted true|false]
    debrief changes show
    debrief changes content --side before|after [--offset N] [--limit N]
    debrief view get
    debrief view set [--theme cobalt2|dark|light|system] [--layout split|unified] [--tree true|false] [--build true|false] [--wrap true|false] [--collapse true|false] [--exclude-tests true|false] [--filter TEXT]
      [--comparison combined|staged|unstaged|baseline|branch] [--baseline REF] [--include-uncommitted true|false] [--browse changes|reviews]
      [--review-tab diff|screenshots] [--comments true|false]
    debrief navigate next | previous | repositories
    debrief refresh | reveal
    debrief sync status | fetch | pull | push [--repository WORKTREE_ID]
    debrief reviews list [--repository REPOSITORY_ID | --all true] [--thread THREAD_ID] [--state active|archived|discarded|all] [--offset N] [--limit N]
    debrief reviews archive REVIEW_ID [--expected-revision N] [--commits SHA1,SHA2] [--thread THREAD_ID]
    debrief reviews discard REVIEW_ID [--expected-revision N] [--thread THREAD_ID]
    debrief reviews restore REVIEW_ID [--expected-revision N] [--thread THREAD_ID]
    debrief reviews capture --repository REPOSITORY_ID --title TITLE --mutation-id UUID
      [--comparison combined|staged|unstaged|baseline|branch] [--baseline REF] [--paths-file JSON_FILE | --all true] [--thread THREAD_ID] [--show true|false]
    debrief reviews update REVIEW_ID --expected-revision N --mutation-id UUID [--title TITLE] [--paths-file JSON_FILE] [--thread THREAD_ID] [--show true|false]
    debrief reviews scope REVIEW_ID --expected-revision N --mutation-id UUID --blocks-file JSON_FILE [--show true|false]
    debrief reviews show REVIEW_ID [--proposal PROPOSAL_ID] [--file-id FILE_ID]
    debrief reviews focus REVIEW_ID --block-id BLOCK_ID [--proposal PROPOSAL_ID]
    debrief reviews next-comment | previous-comment
    debrief reviews files REVIEW_ID [--offset N] [--limit N]
    debrief reviews blocks REVIEW_ID [--file-id FILE_ID] [--unexplained true] [--summary true] [--offset N] [--limit N]
    debrief reviews content REVIEW_ID --file-id FILE_ID --side before|after [--offset N] [--limit N]
    debrief reviews template REVIEW_ID
    debrief reviews proposal REVIEW_ID --proposal PROPOSAL_ID
    debrief reviews submit --file JSON_FILE
    debrief reviews attach --file JSON_FILE
    debrief reviews validate REVIEW_ID [--show true]
    debrief reviews patch REVIEW_ID --proposal PROPOSAL_ID [--offset N] [--limit N]
    debrief reviews evidence REVIEW_ID --evidence-id EVIDENCE_ID
    debrief storage status
    debrief storage reviews [--offset N] [--limit N]
    debrief storage retention [--images never|DAYS] [--text never|DAYS]
    debrief storage purge --scope images|text [--review REVIEW_ID | --repository REPOSITORY_ID | --all true]
      [--older-than DAYS] [--confirm true --plan-id PREVIEW_PLAN_ID]
    debrief storage cleanup [--confirm true --plan-id PREVIEW_PLAN_ID]
    debrief diagnostics status | read [--limit BYTES] | clear
    debrief context prepare --scope file|block|changes|review [--block-id BLOCK_ID]
    debrief context read CONTEXT_ID [--offset N] [--limit N]
    debrief context copy CONTEXT_ID
    debrief operations status --mutation-id UUID
    debrief install --directory EXISTING_BIN_DIRECTORY
    debrief skill path | install --directory EXISTING_SKILLS_DIRECTORY

    Responses use {ok,result,error,code}. Lists return items,total,offset,nextOffset.
    Repository catalog IDs identify shared Git metadata; worktree IDs are checkout paths.
    Review/change/storage --repository paths identify the exact worktree, not the catalog ID.
    Content/patch offsets and limits are bytes; concatenate decoded base64 pages for exact UTF-8.
    Paths for imported JSON and screenshots must be absolute. submit/attach also accept
    --file - for JSON on stdin (under 1 MiB); JSON files may be up to 8 MiB.
    Capture returns immutable file/block IDs. Read blocks, fill a template, submit with
    expectedRevision and a UUID mutationID, then validate to obtain screenshot state IDs.
    Attach actual PNG/JPEG screenshots with proposal/combined scope and before/after phase.
    Open captured diffs immediately with --show true; add notes progressively with merge: true.
    Every block needs a What/Why note and one proposal for complete annotation. UI screenshots are optional.
    Binary, oversized, and submodule previews may require manual review; completeness
    and patch replay support are reported explicitly. Builds/tests are agent-reported.
    Proposals and patch export do not stage, commit, or apply changes to your repository.
    Archive keeps completed groups in Settings; Discard hides unwanted groups there. Both
    retain snapshots/images, are idempotent, and can be undone with reviews restore.
    List defaults to active; use --state all for the full library. Storage purge deletes data.

    Storage purge/cleanup preview by default; execution requires --confirm true and the
    returned --plan-id. Text purging removes complete reviews, including remaining images.
    Image purging keeps captions and review text. Retention is never or 1–36500 days;
    changes apply immediately, then at launch and hourly while open. Both default to never.
    Context prepare freezes a bounded prompt from the selected view; read byte pages or
    copy it to the clipboard. Truncation is explicit; screenshots are not embedded.

    DEBRIEF_DATA_DIR selects the same private data directory for app and CLI.
    Diagnostics work while Debrief is closed: status, bounded read (up to 65536 bytes),
    and clear. Local diagnostics use at most 256 KiB and expire after seven days.
    No implicit launch. A timed-out mutation has an unknown outcome: inspect operations
    status or the review revision, then retry the identical request with the same UUID.
    Exit: 0 success, 1 operation/incomplete validation, 2 usage/connection failure.
    """

    public static func parse(_ arguments: [String]) throws -> ControlRequest {
        let singles = Set(["status", "capabilities", "launch", "quit", "restart", "refresh", "reveal", "install"])
        guard let first = arguments.first else { throw ControlError("Missing command. Run debrief help.") }
        let command: String
        var cursor: Int
        if singles.contains(first) { command = first; cursor = 1 }
        else {
            guard arguments.count >= 2 else { throw ControlError("Missing subcommand. Run debrief help.") }
            command = first + "." + arguments[1]; cursor = 2
        }
        let specs: [String: (String?, Set<String>)] = [
            "status": (nil, []), "capabilities": (nil, []), "launch": (nil, ["app"]), "quit": (nil, []), "restart": (nil, ["app"]),
            "refresh": (nil, []), "reveal": (nil, []), "install": (nil, ["directory"]),
            "sync.status": (nil, ["repository"]), "sync.fetch": (nil, ["repository"]),
            "sync.pull": (nil, ["repository"]), "sync.push": (nil, ["repository"]),
            "repositories.list": (nil, ["offset", "limit"]), "repositories.reload": (nil, []),
            "repositories.open": (nil, ["directory"]), "repositories.select": ("repository", []),
            "repositories.import": (nil, ["file"]), "repositories.update": ("repository", ["directory"]),
            "repositories.remove": ("repository", []), "repositories.organize": (nil, ["sort", "grouped"]),
            "repositories.group": ("repository", ["group"]),
            "worktrees.list": (nil, ["repository", "offset", "limit"]), "worktrees.select": ("worktree", []),
            "groups.list": (nil, []), "groups.add": (nil, ["name"]), "groups.rename": ("group", ["name"]), "groups.remove": ("group", []),
            "changes.list": (nil, ["repository", "comparison", "baseline", "include-uncommitted", "offset", "limit"]),
            "changes.select": (nil, ["path", "repository", "comparison", "baseline", "include-uncommitted"]), "changes.show": (nil, []), "changes.content": (nil, ["side", "offset", "limit"]),
            "view.get": (nil, []), "view.set": (nil, ["theme", "layout", "tree", "build", "wrap", "collapse", "filter", "comparison", "baseline", "browse", "review-tab", "comments", "exclude-tests", "include-uncommitted"]),
            "navigate.next": (nil, []), "navigate.previous": (nil, []),
            "navigate.repositories": (nil, []),
            "reviews.list": (nil, ["repository", "all", "offset", "limit", "thread", "state"]),
            "reviews.archive": ("review", ["expected-revision", "commits", "thread"]),
            "reviews.discard": ("review", ["expected-revision", "thread"]),
            "reviews.restore": ("review", ["expected-revision", "thread"]),
            "reviews.capture": (nil, ["repository", "title", "mutation-id", "comparison", "baseline", "paths-file", "thread", "all", "show"]),
            "reviews.update": ("review", ["title", "paths-file", "expected-revision", "mutation-id", "thread", "show"]),
            "reviews.scope": ("review", ["blocks-file", "expected-revision", "mutation-id", "show"]),
            "reviews.show": ("review", ["proposal", "file-id"]), "reviews.files": ("review", ["offset", "limit"]),
            "reviews.focus": ("review", ["block-id", "proposal"]),
            "reviews.next-comment": (nil, []), "reviews.previous-comment": (nil, []),
            "reviews.blocks": ("review", ["file-id", "offset", "limit", "unexplained", "summary"]), "reviews.content": ("review", ["file-id", "side", "offset", "limit"]),
            "reviews.template": ("review", []), "reviews.submit": (nil, ["file"]), "reviews.attach": (nil, ["file"]),
            "reviews.proposal": ("review", ["proposal"]),
            "reviews.validate": ("review", ["show"]), "reviews.patch": ("review", ["proposal", "offset", "limit"]), "reviews.evidence": ("review", ["evidence-id"]),
            "storage.status": (nil, []), "storage.reviews": (nil, ["offset", "limit"]),
            "storage.retention": (nil, ["images", "text"]),
            "storage.purge": (nil, ["scope", "review", "repository", "all", "older-than", "confirm", "plan-id"]),
            "storage.cleanup": (nil, ["confirm", "plan-id"]),
            "diagnostics.status": (nil, []), "diagnostics.read": (nil, ["limit"]), "diagnostics.clear": (nil, []),
            "context.prepare": (nil, ["scope", "block-id"]), "context.read": ("context", ["offset", "limit"]), "context.copy": ("context", []),
            "operations.status": (nil, ["mutation-id"]), "skill.path": (nil, []), "skill.install": (nil, ["directory"])
        ]
        guard let spec = specs[command] else { throw ControlError("Unknown command. Run debrief help.") }
        var values: [String: String] = [:]
        if let positional = spec.0 {
            guard cursor < arguments.count, !arguments[cursor].hasPrefix("--") else { throw ControlError("Missing \(positional) ID.") }
            values[positional] = arguments[cursor]; cursor += 1
        }
        while cursor < arguments.count {
            let flag = arguments[cursor]
            guard flag.hasPrefix("--"), flag.count > 2 else { throw ControlError("Unexpected argument: \(flag).") }
            let key = String(flag.dropFirst(2))
            guard spec.1.contains(key), values[key] == nil, cursor + 1 < arguments.count else { throw ControlError("Unknown, duplicate, or missing value for \(flag).") }
            values[key] = arguments[cursor + 1]; cursor += 2
        }
        for key in ["offset", "limit", "expected-revision"] where values[key] != nil {
            guard let number = Int(values[key]!), number >= (key == "limit" ? 1 : 0), number <= 1_000_000 else { throw ControlError("Invalid --\(key).") }
        }
        for key in ["tree", "wrap", "collapse", "comments", "exclude-tests", "build", "grouped", "all", "confirm", "unexplained", "summary", "show"] where values[key] != nil {
            guard ["true", "false"].contains(values[key]!) else { throw ControlError("--\(key) must be true or false.") }
        }
        return ControlRequest(command, values)
    }
}
