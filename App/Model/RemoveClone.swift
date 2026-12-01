import Foundation

/// Removing a repository's local clone: into the Trash, never for good, and
/// only after saying what is nowhere else. The server is not touched.
extension AppModel {
    func askRemoveClone(_ repo: ForgeRepo) async {
        guard let slug = slug(repo), clone(of: repo) != nil else { return }
        guard !busy.contains(slug.key) else { return toast("\(repo.name): wait until the current operation ends", .error) }
        // What is said must be true now, not at the last refresh.
        await refreshClone(repo)
        guard let clone = clone(of: repo) else { return }
        if let why = removalRefusal(clone) { return toast("\(repo.name): \(why)", .error) }
        let branches = await branches(of: repo)?.local
        let lost = Self.onlyHere(clone, branches: branches)
        let path = (clone.path as NSString).abbreviatingWithTildeInPath
        var message = "\(path) goes to the Trash, from where it can be put back. The repository on the server stays."
        if !lost.isEmpty { message += "\n\nOnly here:\n" + lost.map { "• " + $0 }.joined(separator: "\n") }
        message += "\n\nFiles git ignores (local settings, Terraform state) go too."
        confirm(title: "Remove the local clone of \(repo.name)?", message: message, button: "Move to Trash", destructive: true) { [weak self] in
            Task { await self?.removeClone(repo, at: clone.path) }
        }
    }

    /// Moves the clone asked about to the Trash.
    @discardableResult
    func removeClone(_ repo: ForgeRepo, at path: String) async -> Bool {
        // The clone may have changed while the question was open.
        guard let slug = slug(repo), let clone = local[slug.key], clone.path == path, !busy.contains(slug.key) else { return false }
        if let why = removalRefusal(clone) {
            toast("\(repo.name): \(why)", .error)
            return false
        }
        busy.insert(slug.key)
        defer { busy.remove(slug.key) }
        do {
            try moveToTrash(URL(fileURLWithPath: path))
        } catch {
            toast("\(repo.name): \(error.localizedDescription)", .error)
            return false
        }
        if fileTarget?.repo.id == repo.id { fileTarget = nil }
        local[slug.key] = nil
        localRevision[slug.key, default: 0] += 1
        watcher.watch(Set(local.values.map(\.path)))
        toast("The local clone of \(repo.name) is in the Trash")
        // Another clone of the same repository shows up again.
        await scan(full: false)
        return true
    }

    /// Why a folder must not be thrown away whole; nil when it may.
    func removalRefusal(_ clone: Repo) -> String? {
        let path = Self.settled(clone.path)
        func holds(_ other: String) -> Bool { other == path || other.hasPrefix(path + "/") }
        if holds(Self.settled(NSHomeDirectory())) || path == "/" { return "its folder holds your home folder" }
        if let workdir, holds(Self.settled(workdir)) { return "its folder holds the whole working directory" }
        let inside = local.values.filter { $0.path != clone.path && holds(Self.settled($0.path)) }.map(\.name).sorted()
        if !inside.isEmpty { return "other clones are inside its folder (\(inside.prefix(3).joined(separator: ", ")))" }
        var folder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path + "/.git", isDirectory: &folder) else { return "its folder is not a git clone" }
        if !folder.boolValue { return "it is a git worktree or submodule of another clone; remove it with git" }
        let trees = (try? FileManager.default.contentsOfDirectory(atPath: path + "/.git/worktrees")) ?? []
        if !trees.isEmpty { return "other git worktrees use it (\(trees.sorted().prefix(3).joined(separator: ", "))); remove them first" }
        return nil
    }

    private nonisolated static func settled(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path }

    /// What the clone has and the server does not, as far as git knows.
    nonisolated static func onlyHere(_ clone: Repo, branches: [LocalBranch]?) -> [String] {
        func names(_ list: [LocalBranch]) -> String {
            list.prefix(4).map(\.name).joined(separator: ", ") + (list.count > 4 ? " and \(list.count - 4) more" : "")
        }
        func count(_ n: Int, _ one: String, _ many: String) -> String { "\(n) \(n == 1 ? one : many)" }
        var lost: [String] = []
        if !clone.state.isEmpty { lost.append("an unfinished operation (\(clone.state))") }
        if clone.changes > 0 { lost.append(count(clone.changes, "uncommitted change", "uncommitted changes")) }
        if clone.stashes > 0 { lost.append(count(clone.stashes, "stash", "stashes")) }
        guard let branches else { return lost + ["perhaps commits: the branches could not be read"] }
        let ahead = branches.filter { !$0.upstream.isEmpty && !$0.gone && $0.ahead > 0 }
        if !ahead.isEmpty { lost.append("\(count(ahead.reduce(0) { $0 + $1.ahead }, "commit", "commits")) not pushed: \(names(ahead))") }
        let local = branches.filter { $0.upstream.isEmpty }
        if !local.isEmpty { lost.append("\(count(local.count, "branch", "branches")) not on the server: \(names(local))") }
        let gone = branches.filter { !$0.upstream.isEmpty && $0.gone }
        if !gone.isEmpty { lost.append("\(count(gone.count, "branch", "branches")) gone from the server, usually merged: \(names(gone))") }
        if clone.detached { lost.append("commits made on no branch, if any (detached HEAD)") }
        return lost
    }
}
