import XCTest
@testable import GitNestView

final class GiteaTests: XCTestCase {
    private func task(_ id: Int, _ run: Int, _ name: String, _ status: String, branch: String = "main", sha: String = "abc") -> GiteaTask {
        GiteaTask(id: id, name: name, headBranch: branch, headSHA: sha, runNumber: run, event: "push", displayTitle: "Title \(run)", status: status,
                  workflowID: "ci.yaml", url: "https://g.example.test/o/r/actions/runs/\(run)",
                  created: Date(timeIntervalSince1970: 1000), updated: Date(timeIntervalSince1970: 1065), started: Date(timeIntervalSince1970: 1000))
    }

    func testVersions() {
        XCTAssertTrue(GiteaTask.isGitea(version: "1.24.6"))
        XCTAssertTrue(GiteaTask.isGitea(version: "1.25.0+dev-12-gabc"))
        XCTAssertFalse(GiteaTask.isGitea(version: "17.0.1+gitea-1.22.0"))
        XCTAssertFalse(GiteaTask.isGitea(version: "1.21.11-0+forgejo"))
    }

    func testTasksBecomeRuns() {
        // Run 7: build failed, then was run again and passed; deploy runs. Run 8 failed.
        let runs = GiteaTask.runs([task(14, 8, "build", "failure"), task(13, 7, "deploy", "running"), task(12, 7, "build", "success"), task(10, 7, "build", "failure")])
        XCTAssertEqual(runs.map(\.id), [8, 7])
        XCTAssertEqual(runs.map(\.state), [.failure, .running])
        XCTAssertEqual(runs[0].title, "Title 8")
        XCTAssertEqual(runs[0].duration, "1m 05s")
        XCTAssertNil(runs[1].stopped)
    }

    func testJobsTakePlacesAndWaitingOnesFromStatuses() throws {
        func status(_ id: Int, _ state: String, _ context: String, _ target: String) -> CommitStatus {
            CommitStatus(id: id, status: state, context: context, targetURL: target)
        }
        let jobs = GiteaTask.jobs([task(12, 7, "plan", "success"), task(11, 7, "lint", "success"), task(9, 6, "plan", "failure")], statuses: [
            status(1, "pending", "CI / apply (push)", "/o/r/actions/runs/7/jobs/2"),
            status(2, "success", "CI / plan (push)", "/o/r/actions/runs/7/jobs/0"),
            status(3, "success", "CI / lint (push)", "/o/r/actions/runs/7/jobs/1"),
            status(4, "failure", "CI / plan (push)", "/o/r/actions/runs/6/jobs/0"),
        ], run: 7, path: "/o/r/actions/runs/7")
        XCTAssertEqual(jobs.map(\.name), ["plan", "lint", "apply"])
        XCTAssertEqual(jobs.map(\.index), [0, 1, 2])
        XCTAssertEqual(jobs.map(\.hasStarted), [true, true, false])
        XCTAssertEqual(jobs.map(\.state), [.success, .success, .waiting])
        XCTAssertEqual(jobs[0].id, 12)
        XCTAssertEqual(jobs[0].duration, "1m 05s")
    }

    func testTaskInALog() {
        XCTAssertEqual(GiteaTask.taskID(inLog: "2026-07-28T11:04:27Z act-runner-0(version:v0.2.13) received task 40036 of job x, be triggered"), 40036)
        XCTAssertNil(GiteaTask.taskID(inLog: "hello"))
    }

    func testWhatADeletedBranchLoses() {
        func branch(upstream: String = "origin/x", ahead: Int = 0, gone: Bool = false) -> LocalBranch {
            LocalBranch(name: "x", upstream: upstream, current: false, remote: false, ahead: ahead, behind: 0, gone: gone, updated: "", subject: "")
        }
        XCTAssertTrue(AppModel.deletionNote(branch()).contains("only the local copy"))
        XCTAssertTrue(AppModel.deletionNote(branch(ahead: 2)).contains("2 commits are not on the server"))
        XCTAssertTrue(AppModel.deletionNote(branch(gone: true)).contains("gone"))
        XCTAssertTrue(AppModel.deletionNote(branch(upstream: "")).contains("never pushed"))
    }

    /// A real Gitea, read without a token: GNV_GITEA_HOST and GNV_GITEA_REPO
    /// (a public repository with pipelines).
    func testLiveGitea() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let host = env["GNV_GITEA_HOST"], let name = env["GNV_GITEA_REPO"] else { throw XCTSkip("GNV_GITEA_HOST is not set") }
        let parts = name.split(separator: "/").map(String.init)
        let repo = RepoSlug(host: host, owner: parts[0], name: parts[1])
        let client = ForgejoClient(host: host, token: nil)
        let runs = try await client.runs(repo, limit: 5)
        XCTAssertEqual(runs.count, 5)
        let branch = try XCTUnwrap(runs[0].prettyRef)
        let filtered = try await client.runs(repo, limit: 5, branch: branch)
        XCTAssertTrue(filtered.contains { $0.id == runs[0].id })
        let jobs = try await client.jobs(repo, run: runs[0].id)
        let job = try XCTUnwrap(jobs.first)
        let log = try await client.jobLog(repo, job: job.id, from: 0)
        let text = String(decoding: try XCTUnwrap(log), as: UTF8.self)
        XCTAssertEqual(GiteaTask.taskID(inLog: text), job.id, "the log is this job's")
        let rest = try await client.jobLog(repo, job: job.id, from: 100)
        XCTAssertEqual(rest?.count, (log?.count ?? 0) - 100)
        let again = try await client.job(repo, id: job.id)
        XCTAssertEqual(again.id, job.id)
        // The same log found by looking, when the place is not known.
        let other = try await client.jobs(repo, run: runs[1].id)
        XCTAssertFalse(other.isEmpty)
        await GiteaCache.shared.forgetPlaces()
        let found = try await client.jobLog(repo, job: other[0].id, from: 0)
        XCTAssertEqual(GiteaTask.taskID(inLog: String(decoding: found ?? Data(), as: UTF8.self)), other[0].id)
    }
}
