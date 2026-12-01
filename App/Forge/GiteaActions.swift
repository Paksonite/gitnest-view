import Foundation

/// Pipelines on Gitea. Its API has no list of runs like Forgejo's: it lists
/// "tasks", one for each job a runner took, and those are put together into
/// runs here. Jobs no runner took yet are known from the commit's statuses.
///
/// A run's id here is its number in the repository, a job's the id of its
/// newest task; a job without a task has a negative id of its own.
struct GiteaTask: Decodable, Hashable, Sendable {
    var id: Int
    var name: String
    var headBranch: String?
    var headSHA: String?
    var runNumber: Int
    var event: String?
    var displayTitle: String?
    var status: String
    var workflowID: String?
    var url: String?
    var created: Date?
    var updated: Date?
    var started: Date?

    enum CodingKeys: String, CodingKey {
        case id, name, event, status, url
        case headBranch = "head_branch"
        case headSHA = "head_sha"
        case runNumber = "run_number"
        case displayTitle = "display_title"
        case workflowID = "workflow_id"
        case created = "created_at"
        case updated = "updated_at"
        case started = "run_started_at"
    }

    var state: CheckState { CheckState(forge: status) }

    struct Page: Decodable { var workflow_runs: [GiteaTask]? }

    /// The newest task of each job, in the order the jobs were first taken:
    /// running a job again makes a new task under the same name.
    static func newest(_ tasks: [GiteaTask]) -> [GiteaTask] {
        var first: [String: Int] = [:]
        var last: [String: GiteaTask] = [:]
        for task in tasks {
            first[task.name] = min(first[task.name] ?? task.id, task.id)
            if task.id >= (last[task.name]?.id ?? 0) { last[task.name] = task }
        }
        return last.values.sorted { (first[$0.name] ?? 0) < (first[$1.name] ?? 0) }
    }

    /// The runs behind a list of tasks, newest first.
    static func runs(_ tasks: [GiteaTask]) -> [WorkflowRun] {
        Dictionary(grouping: tasks, by: \.runNumber).compactMap { number, all in
            let jobs = newest(all)
            guard let one = jobs.first else { return nil }
            let states = jobs.map(\.state)
            let status: String = if states.contains(.running) { "running" }
                else if states.contains(.waiting) || states.contains(.unknown) { "waiting" }
                else if states.contains(.failure) { "failure" }
                else if states.contains(.cancelled) { "cancelled" }
                else if states.contains(.success) { "success" }
                else { "skipped" }
            let finished = CheckState(forge: status).isFinished
            return WorkflowRun(id: number, title: one.displayTitle ?? one.name, workflowID: one.workflowID, indexInRepo: number,
                               prettyRef: one.headBranch, commitSHA: one.headSHA, event: one.event, status: status,
                               started: jobs.compactMap(\.started).filter { $0.timeIntervalSince1970 > 0 }.min(),
                               stopped: finished ? jobs.compactMap(\.updated).max() : nil,
                               created: jobs.compactMap(\.created).min(), htmlURL: one.url, triggerUser: nil,
                               triggerEvent: one.event, scheduleID: nil)
        }
        .sorted { $0.id > $1.id }
    }

    /// The jobs of one run: from its tasks, and from the statuses of its
    /// commit, which also name the jobs still waiting and each job's place.
    static func jobs(_ tasks: [GiteaTask], statuses: [CommitStatus], run: Int, path: String) -> [WorkflowJob] {
        var left = newest(tasks.filter { $0.runNumber == run })
        let url = left.first?.url
        func job(_ task: GiteaTask, index: Int?) -> WorkflowJob {
            var job = WorkflowJob(id: task.id, runID: run, name: task.name, status: task.status, taskID: task.id,
                                  htmlURL: url.map { page in index.map { "\(page)/jobs/\($0)" } ?? page }, steps: [])
            job.index = index
            job.started = task.started.flatMap { $0.timeIntervalSince1970 > 0 ? $0 : nil }
            job.stopped = job.state.isFinished ? task.updated : nil
            return job
        }
        var found: [WorkflowJob] = []
        let placed = statuses.compactMap { status in status.jobReference.map { (status, $0) } }
            .filter { $0.1.runNumber == run && $0.1.runPath.hasSuffix(path) }
            .sorted { $0.1.jobIndex < $1.1.jobIndex }
        var seen = Set<Int>()
        for (status, reference) in placed where seen.insert(reference.jobIndex).inserted {
            // "Workflow / job (event)"
            if let at = left.firstIndex(where: { status.context.contains(" / \($0.name) (") || status.context == $0.name }) {
                found.append(job(left.remove(at: at), index: reference.jobIndex))
            } else {
                var name = status.context
                if let slash = name.range(of: " / ") { name = String(name[slash.upperBound...]) }
                if name.hasSuffix(")"), let open = name.range(of: " (", options: .backwards) { name = String(name[..<open.lowerBound]) }
                var waiting = WorkflowJob(id: -(run * 1000 + reference.jobIndex + 1), runID: run, name: name, status: status.status,
                                          htmlURL: status.targetURL, steps: [])
                waiting.index = reference.jobIndex
                found.append(waiting)
            }
        }
        return found + left.map { job($0, index: nil) }
    }

    /// The task a log belongs to, from the runner's first line:
    /// "… received task 40036 of job build, be triggered by event: push".
    static func taskID(inLog head: String) -> Int? {
        guard let range = head.range(of: "received task ") else { return nil }
        return Int(head[range.upperBound...].prefix { $0.isNumber })
    }

    /// "1.24.6" is Gitea's; Forgejo says "17.0.1+gitea-1.22.0".
    static func isGitea(version: String) -> Bool {
        version.hasPrefix("1.") && !version.lowercased().contains("gitea-") && !version.lowercased().contains("forgejo")
    }
}

/// What is known of Gitea servers while the app runs: which hosts they are,
/// the task lists just read (several views ask at once), and each job's place.
actor GiteaCache {
    static let shared = GiteaCache()
    private var gitea: [URL: Bool] = [:]
    private var pages: [String: (read: Date, tasks: [GiteaTask])] = [:]
    private var places: [String: (run: Int, index: Int?)] = [:]

    func isGitea(_ base: URL) -> Bool? { gitea[base] }
    func remember(_ base: URL, isGitea: Bool) { gitea[base] = isGitea }

    func page(_ key: String) -> [GiteaTask]? {
        guard let page = pages[key], page.read.timeIntervalSinceNow > -3 else { return nil }
        return page.tasks
    }
    func remember(_ key: String, page tasks: [GiteaTask]) {
        pages = pages.filter { $0.value.read.timeIntervalSinceNow > -3 }
        pages[key] = (.now, tasks)
    }

    func forgetPlaces() { places = [:] }
    func place(_ key: String) -> (run: Int, index: Int?)? { places[key] }
    func remember(_ key: String, run: Int, index: Int?) { places[key] = (run, index ?? places[key]?.index) }
}

extension ForgejoClient {
    /// Whether this server is Gitea; asked once per server, and only when an
    /// answer was not Forgejo's.
    func isGitea() async -> Bool {
        if let known = await GiteaCache.shared.isGitea(baseURL) { return known }
        guard let version = try? await version() else { return false }
        let answer = GiteaTask.isGitea(version: version)
        await GiteaCache.shared.remember(baseURL, isGitea: answer)
        return answer
    }

    /// Runs Forgejo's way of reading something, or Gitea's where the server
    /// turns out to be Gitea: it has no such address, or answers in a shape
    /// of its own.
    func forgejoOrGitea<T: Sendable>(_ forgejo: () async throws -> T, gitea: () async throws -> T) async throws -> T {
        if await GiteaCache.shared.isGitea(baseURL) == true { return try await gitea() }
        do {
            return try await forgejo()
        } catch let error as ForgeError {
            switch error {
            case .notFound, .notAnswer:
                if await isGitea() { return try await gitea() }
                throw error
            default: throw error
            }
        }
    }

    /// One page of tasks, newest first. A repository with Actions switched
    /// off has none (the server answers 403 or 404).
    private func tasks(_ repo: RepoSlug, page: Int) async throws -> [GiteaTask] {
        let key = "\(baseURL.absoluteString)|\(repo.key)|\(token ?? "")|\(page)"
        if let known = await GiteaCache.shared.page(key) { return known }
        let list: [GiteaTask]
        do {
            let answer: GiteaTask.Page = try await get("repos/\(repo.owner)/\(repo.name)/actions/tasks", query: [
                .init(name: "page", value: String(page)), .init(name: "limit", value: "50"),
            ])
            list = answer.workflow_runs ?? []
        } catch ForgeError.notFound {
            list = []
        } catch ForgeError.forbidden {
            list = []
        }
        await GiteaCache.shared.remember(key, page: list)
        return list
    }

    func giteaRuns(_ repo: RepoSlug, limit: Int, headSHA: String?, branch: String?) async throws -> [WorkflowRun] {
        var all: [GiteaTask] = []
        func wanted() -> [WorkflowRun] {
            GiteaTask.runs(all).filter { run in
                (headSHA == nil || run.commitSHA == headSHA)
                    && (branch == nil || (run.prettyRef == branch && run.trigger?.hasPrefix("pull_request") != true))
            }
        }
        // The API filters nothing: a few pages are read and sifted here. One
        // run more than asked for, as the last one's tasks may go on.
        for page in 1...3 {
            let batch = try await tasks(repo, page: page)
            all += batch
            if batch.count < 50 || wanted().count > limit { break }
        }
        return Array(wanted().prefix(limit))
    }

    func giteaJobs(_ repo: RepoSlug, run: Int) async throws -> [WorkflowJob] {
        var all: [GiteaTask] = []
        for page in 1...6 {
            let batch = try await tasks(repo, page: page)
            all += batch
            if batch.count < 50 || (batch.last?.runNumber ?? 0) < run { break }
        }
        let mine = all.filter { $0.runNumber == run }
        var statuses: [CommitStatus] = []
        if let sha = mine.first?.headSHA { statuses = (try? await combinedStatus(repo, ref: sha))?.checks ?? [] }
        let jobs = GiteaTask.jobs(mine, statuses: statuses, run: run, path: "/\(repo.owner)/\(repo.name)/actions/runs/\(run)")
        // A run of one job: its place needs no looking for.
        let only = jobs.count == 1
        for job in jobs {
            await GiteaCache.shared.remember(placeKey(repo, job.id), run: run, index: job.index ?? (only ? 0 : nil))
        }
        return jobs
    }

    func giteaJob(_ repo: RepoSlug, id: Int) async throws -> WorkflowJob {
        var run = await GiteaCache.shared.place(placeKey(repo, id))?.run
        if run == nil, id > 0 {
            for page in 1...3 where run == nil { run = try await tasks(repo, page: page).first { $0.id == id }?.runNumber }
        }
        guard let run, let job = try await giteaJobs(repo, run: run).first(where: { $0.id == id }) else { throw ForgeError.notFound }
        return job
    }

    /// A job's log from the server's web pages: the API hands logs out only
    /// by an id it tells nobody. Public repositories answer anyone, the rest
    /// the web session the user signed in to.
    func giteaJobLog(_ repo: RepoSlug, job id: Int, from offset: Int) async throws -> Data? {
        guard id > 0 else { return nil } // no runner took it yet
        if await GiteaCache.shared.place(placeKey(repo, id)) == nil { _ = try await giteaJob(repo, id: id) }
        guard let place = await GiteaCache.shared.place(placeKey(repo, id)) else { return nil }
        var index = place.index
        if index == nil {
            // The place in the run is not told: each log's first line names its task.
            var first: Int?
            for candidate in 0..<30 {
                guard let head = try await giteaWebLog(repo, run: place.run, index: candidate, range: "bytes=0-399") else { continue }
                let task = GiteaTask.taskID(inLog: String(decoding: head.prefix(400), as: UTF8.self))
                if task == id { index = candidate; break }
                if candidate == 0 { first = task } else if task != nil, task == first { break } // past the last job: the first one again
            }
            guard let index else { return nil }
            await GiteaCache.shared.remember(placeKey(repo, id), run: place.run, index: index)
        }
        guard let index else { return nil }
        return try await giteaWebLog(repo, run: place.run, index: index, range: offset > 0 ? "bytes=\(offset)-" : nil, from: offset)
    }

    private func giteaWebLog(_ repo: RepoSlug, run: Int, index: Int, range: String?, from offset: Int = 0) async throws -> Data? {
        let host = baseURL.host ?? repo.host
        let cookies = await ForgeWebSession.cookies(for: host)
        var request = URLRequest(url: baseURL.appending(path: "\(repo.owner)/\(repo.name)/actions/runs/\(run)/jobs/\(index)/logs"), timeoutInterval: 20)
        // No token here: web pages do not take it. Only this session's cookies.
        request.httpShouldHandleCookies = false
        for (field, value) in HTTPCookie.requestHeaderFields(with: cookies) { request.setValue(value, forHTTPHeaderField: field) }
        if let range { request.setValue(range, forHTTPHeaderField: "Range") }
        let (data, response) = try await session.data(for: request, delegate: NoRedirects())
        guard let http = response as? HTTPURLResponse else { throw ForgeError.notAnswer }
        switch http.statusCode {
        case 206: return data
        case 200: return offset < data.count ? data.dropFirst(offset) : Data()
        case 416: return Data()
        case 300..<400, 401, 403: throw ForgeWebSession.Failure.signInNeeded(host)
        case 404, 500:
            // A private repository does not exist for who is not signed in.
            if await isPrivate(repo), await !ForgeWebSession.signedIn(host) { throw ForgeWebSession.Failure.signInNeeded(host) }
            return nil
        default: throw ForgeError.http(http.statusCode)
        }
    }

    /// Anything but a public repository of a public owner asks for a session.
    private func isPrivate(_ repo: RepoSlug) async -> Bool {
        guard let url = URL(string: "\(baseURL.absoluteString)/api/v1/repos/\(repo.owner)/\(repo.name)") else { return true }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpShouldHandleCookies = false
        guard let (_, response) = try? await session.data(for: request, delegate: NoRedirects()) else { return false }
        return (response as? HTTPURLResponse)?.statusCode != 200
    }

    private func placeKey(_ repo: RepoSlug, _ job: Int) -> String { "\(baseURL.absoluteString)|\(repo.key)|\(job)" }
}
