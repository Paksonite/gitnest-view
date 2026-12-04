import Foundation

/// A local repository as the engine reports it (`repos.scan`, `repos.status`).
struct Repo: Codable, Identifiable, Hashable, Sendable {
    var path: String
    var name: String
    var branch: String
    var detached: Bool
    var hasUpstream: Bool
    var upstreamGone: Bool
    var ahead: Int
    var behind: Int
    var changes: Int
    var conflicts: Bool
    var stashes: Int
    /// Empty, or an operation in progress: "merging", "rebasing", …
    var state: String
    var lastCommit: Int
    var lastUsed: Int
    var remote: Remote

    var id: String { path }

    /// Where the repository lives on a forge; nil for local-only repositories
    /// and remotes that are not host/owner/repo.
    var slug: RepoSlug? {
        guard !remote.host.isEmpty, !remote.owner.isEmpty, !remote.repo.isEmpty else { return nil }
        return RepoSlug(host: remote.host, owner: remote.owner, name: remote.repo)
    }
}

struct Remote: Codable, Hashable, Sendable {
    var url: String
    var host: String
    var owner: String
    var repo: String
    var web: String
}

struct RepoSlug: Hashable, Sendable {
    var host: String
    var owner: String
    var name: String

    /// Hosts and names compare without case, as forges treat them.
    var key: String { "\(host)/\(owner)/\(name)".lowercased() }
}

struct ScanResult: Decodable, Sendable {
    var repos: [Repo]
}

struct CoreInfo: Decodable, Sendable {
    var version: String
    var git: String
    var gitError: String
    var config: String
}

struct HeadCommit: Decodable, Sendable {
    var sha: String
    var subject: String?
}

struct ScanParams: Encodable, Sendable {
    var roots: [String]
    var full = false
}

/// An access token for git over HTTPS, passed to the engine for one call.
struct GitAuth: Encodable, Sendable {
    var host: String
    var user: String
    var token: String
}

struct RepoParams: Encodable, Sendable {
    var path: String
    var auth: GitAuth?
}

struct CloneParams: Encodable, Sendable {
    var url: String
    var dest: String
    var auth: GitAuth?
    /// Names the clone in the engine's progress notifications.
    var progress: String?
}

/// What git says while cloning: "Receiving objects 45% (450/1000), 12.00 MiB | 3.00 MiB/s".
struct CoreProgress: Decodable, Equatable, Sendable {
    var id: String
    var phase: String
    var percent: Int
    var done: Int64?
    var total: Int64?
    var detail: String?

    /// Bytes received so far: "58.79 MiB | 12.92 MiB/s" → 61 645 865.
    var received: Int64? {
        guard let detail, phase == "Receiving objects" else { return nil }
        let words = (detail.split(separator: "|").first ?? "").split(separator: " ")
        guard words.count >= 2, let number = Double(words[0]) else { return nil }
        let scale: Double = switch words[1] {
        case "GiB": 1_073_741_824
        case "MiB": 1_048_576
        case "KiB": 1024
        default: 1
        }
        return Int64(number * scale)
    }

    /// This phase's share done. git counts objects, so a few big files
    /// read as 2% at half the bytes; with the repository's size known the
    /// bytes count too.
    func part(expected bytes: Int64? = nil) -> Double {
        var part = Double(min(100, max(0, percent))) / 100
        if let bytes, bytes > 0, let received {
            part = max(part, min(0.99, Double(received) / Double(bytes)))
        }
        return part
    }

    /// The whole clone, 0...1: the download is most of it, then the deltas
    /// are worked out, then the files written.
    var overall: Double { overall(expected: nil) }

    func overall(expected bytes: Int64?) -> Double {
        let part = part(expected: bytes)
        switch phase {
        case "Enumerating objects", "Counting objects", "Compressing objects": return 0.05 * part
        case "Receiving objects": return 0.05 + 0.65 * part
        case "Resolving deltas": return 0.70 + 0.15 * part
        case "Updating files", "Checking out files": return 0.85 + 0.15 * part
        default: return 0.05 * part
        }
    }

    /// "Cloning 34% · 3.00 MiB/s": the whole clone, and the speed while downloading.
    var shortText: String { shortText(expected: nil) }

    func shortText(expected bytes: Int64?) -> String {
        var text = "Cloning \(Int((overall(expected: bytes) * 100).rounded()))%"
        if let speed = detail?.split(separator: "|").last, detail?.contains("|") == true {
            text += " · " + speed.trimmingCharacters(in: .whitespaces)
        }
        return text
    }

    /// "Receiving objects · 45% · 12.00 MiB | 3.00 MiB/s".
    var text: String { text(expected: nil) }

    func text(expected bytes: Int64?) -> String {
        var parts = [phase, "\(Int((part(expected: bytes) * 100).rounded()))%"]
        if var detail, !detail.isEmpty {
            if let bytes, bytes > 0, received != nil {
                // In git's own units, so the two numbers read alike.
                let units: [(Double, String)] = [(1_073_741_824, "GiB"), (1_048_576, "MiB"), (1024, "KiB")]
                let (scale, unit) = units.first { Double(bytes) >= $0.0 } ?? (1, "bytes")
                let size = "\(Int((Double(bytes) / scale).rounded())) \(unit)"
                detail = detail.replacingOccurrences(of: " |", with: " of ~\(size) |")
            }
            parts.append(detail)
        }
        return parts.joined(separator: " · ")
    }
}

struct CheckoutParams: Encodable, Sendable {
    var path: String
    var name: String
    var remote: Bool
}

struct LogParams: Encodable, Sendable {
    var path: String
    var limit: Int
}

struct LocalBranch: Decodable, Identifiable, Hashable, Sendable {
    var name: String
    var upstream: String
    var current: Bool
    var remote: Bool
    var ahead: Int
    var behind: Int
    var gone: Bool
    var updated: String
    var subject: String

    var id: String { (remote ? "r:" : "l:") + name }
}

struct BranchList: Decodable, Sendable {
    var local: [LocalBranch]
    var remote: [LocalBranch]
}

struct ChangedFile: Decodable, Identifiable, Hashable, Sendable {
    var path: String
    var orig: String
    var staged: Bool
    var unstaged: Bool
    var untracked: Bool
    var conflict: Bool
    var code: String

    var id: String { path }
}

struct ChangedFiles: Decodable, Sendable {
    var files: [ChangedFile]
}

struct LocalCommit: Decodable, Identifiable, Hashable, Sendable {
    var sha: String
    var short: String
    var author: String
    var when: String
    var subject: String
    var refs: String

    var id: String { sha }
}

struct CommitList: Decodable, Sendable {
    var commits: [LocalCommit]
}

struct PathsParams: Encodable, Sendable {
    var paths: [String]
}

struct PathParams: Encodable, Sendable {
    var path: String
}

struct WorkflowParseParams: Encodable, Sendable {
    var content: String
}

// MARK: - Local work (Changes, History)

struct FileDiff: Decodable, Hashable, Sendable {
    struct Line: Decodable, Hashable, Sendable {
        var kind: String // "+", "-", " " or "\\"
        var text: String
        var old: Int
        var new: Int

        var isChange: Bool { kind == "+" || kind == "-" }
    }

    struct Hunk: Decodable, Hashable, Sendable {
        var header: String
        var lines: [Line]?

        var rows: [Line] { lines ?? [] }
    }

    /// What a new folder git lists as one entry holds (one with its own
    /// repository inside): paths from the clone's root.
    struct Folder: Decodable, Hashable, Sendable {
        var files: [String]
        var repo: Bool
        var cut: Bool
    }

    var path: String
    var staged: Bool
    var hunks: [Hunk]
    var binary: Bool
    var truncated: Bool
    var digest: String
    var folder: Folder?
}

/// One line of a diff, by position, as the engine's line staging takes it.
struct LineRef: Codable, Hashable, Sendable {
    var Hunk: Int
    var Line: Int
}

/// A row of a drawn diff: a hunk's header (line nil) or one of its lines,
/// with an identity unique across the whole diff.
struct DiffItem: Identifiable, Hashable, Sendable {
    var hunk: Int
    var line: LineRef?

    var id: String { line.map { "\($0.Hunk):\($0.Line)" } ?? "\(hunk)" }

    static func items(of diff: FileDiff) -> [DiffItem] {
        diff.hunks.enumerated().flatMap { h, hunk in
            [DiffItem(hunk: h)] + hunk.rows.indices.map { DiffItem(hunk: h, line: LineRef(Hunk: h, Line: $0)) }
        }
    }
}

struct FileRef: Encodable, Sendable {
    var path: String
    var orig: String
    var untracked: Bool
    var code: String

    init(_ file: ChangedFile) {
        path = file.path
        orig = file.orig
        untracked = file.untracked
        code = file.code
    }
}

struct BehindBranch: Decodable, Identifiable, Hashable, Sendable {
    var path: String
    var branch: String
    var current: Bool
    var behind: Int
    var ahead: Int
    var ok: Bool
    var note: String
    /// The newest commits the pull brings (up to 30), newest first.
    var incoming: [Incoming]?

    struct Incoming: Decodable, Hashable, Sendable {
        var short: String
        var subject: String
        var author: String
        var when: String
    }

    var id: String { path + "\u{1F}" + branch }
}

struct RepoResult: Decodable, Hashable, Sendable {
    var path: String
    var error: String?
}

struct FetchAllResult: Decodable, Sendable {
    var results: [RepoResult]
    var rows: [BehindBranch]
}

struct FastForwardResult: Decodable, Sendable {
    struct Item: Decodable, Hashable, Sendable {
        var path: String
        var branch: String
        var error: String?
    }
    var results: [Item]
}

struct Stash: Decodable, Identifiable, Hashable, Sendable {
    var ref: String
    var message: String
    var when: String
    var id: String { ref }
}

struct StashList: Decodable, Sendable {
    var stashes: [Stash]
}

struct HistoryCommit: Decodable, Identifiable, Hashable, Sendable {
    var sha: String
    var short: String
    var author: String
    var when: String
    var subject: String
    var refs: String
    var parents: [String]
    var merge: Bool
    var unpushed: Bool
    var id: String { sha }
}

struct History: Decodable, Sendable {
    var commits: [HistoryCommit]
    var undo: String
}

struct RewriteResult: Decodable, Sendable {
    var needsConfirm: Bool?
    var remotes: [String]?
}

struct TextResult: Decodable, Sendable {
    var text: String
}

struct MessageResult: Decodable, Sendable {
    var message: String
}

struct CountResult: Decodable, Sendable {
    var count: Int
}

struct ActivityCommit: Decodable, Hashable, Sendable {
    var path: String
    var unix: Int
    var short: String
    var author: String
    var subject: String
}

struct ActivityResult: Decodable, Sendable {
    var commits: [ActivityCommit]
}

/// A declaration of the Terraform configuration (`repo.resources`).
struct TFItem: Decodable, Identifiable, Hashable, Sendable {
    var kind: String // resource, data, module, unit
    var type: String
    var name: String
    var file: String
    var line: Int
    var source: String
    var many: Bool
    var address: String
    var id: String { "\(file):\(line):\(address)" }
}

struct TFItems: Decodable, Sendable {
    var items: [TFItem]
}

struct GitTag: Decodable, Identifiable, Hashable, Sendable {
    var name: String
    var short: String
    var subject: String
    var when: String
    var annotated: Bool
    var id: String { name }
}

struct TagList: Decodable, Sendable {
    var tags: [GitTag]
}

struct GrepMatch: Decodable, Hashable, Sendable {
    var file: String
    var line: Int
    var text: String
}

struct GrepHit: Decodable, Identifiable, Hashable, Sendable {
    var path: String
    var matches: [GrepMatch]
    var error: String?
    var id: String { path }
}

struct GrepResult: Decodable, Sendable {
    var results: [GrepHit]
}

struct ModuleUse: Decodable, Hashable, Sendable {
    var path: String
    var item: TFItem.Raw
}

struct ModuleUses: Decodable, Sendable {
    var uses: [ModuleUse]
}

extension TFItem {
    /// An item as `repos.modules` sends it (no address field).
    struct Raw: Decodable, Hashable, Sendable {
        var kind: String
        var type: String
        var name: String
        var file: String
        var line: Int
        var source: String
        var many: Bool
    }
}

/// What merging one branch into another would change (`repo.compare`).
struct BranchComparison: Decodable, Equatable, Sendable {
    struct File: Decodable, Equatable, Identifiable, Sendable {
        var path: String
        var old: String?
        /// added, modified, deleted, renamed.
        var status: String
        var added: Int
        var removed: Int
        var binary: Bool?
        var id: String { path }
        var deleted: Bool { status == "deleted" }
    }

    var base: String
    var head: String
    var files: [File]
    var patch: String
    var truncated: Bool?
    var stale: Bool?

    var added: Int { files.reduce(0) { $0 + $1.added } }
    var removed: Int { files.reduce(0) { $0 + $1.removed } }
    var deletedFiles: [File] { files.filter(\.deleted) }
}

/// A file's uncommitted lines against the last commit (`repo.linechanges`).
struct LineChanges: Decodable, Equatable, Sendable {
    var added: [Int]
    var modified: [Int]
    /// Lines were removed after this line (0: at the top).
    var deleted: [Int]
    var untracked: Bool?

    var count: Int { added.count + modified.count + deleted.count }
    var isEmpty: Bool { count == 0 && untracked != true }
    /// The first changed line, to open the file there.
    var first: Int? { (added + modified + deleted.map { max(1, $0) }).min() }
}
