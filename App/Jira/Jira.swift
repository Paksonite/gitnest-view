import AppKit
import Foundation

@MainActor func NSWorkspaceOpen(_ url: URL) -> Bool { openExternal(url) }

/// A ticket assigned to the user.
struct JiraIssue: Decodable, Identifiable, Hashable, Sendable {
    struct Person: Decodable, Hashable, Sendable {
        var accountId: String?
        var displayName: String?
    }
    struct Comments: Decodable, Hashable, Sendable {
        struct Item: Decodable, Hashable, Sendable {
            var id: String
            var author: Person?
        }
        var total: Int?
        var comments: [Item]?
    }
    struct Fields: Decodable, Hashable, Sendable {
        struct Status: Decodable, Hashable, Sendable {
            struct Category: Decodable, Hashable, Sendable { var key: String? } // new, indeterminate, done
            var name: String
            var statusCategory: Category?
        }
        struct Named: Decodable, Hashable, Sendable { var name: String }

        var summary: String
        var status: Status
        var issuetype: Named?
        var priority: Named?
        var updated: String?
        var created: String?
        var comment: Comments?
    }

    var id: String
    var key: String
    var fields: Fields

    var inProgress: Bool { fields.status.statusCategory?.key == "indeterminate" }
    var done: Bool { fields.status.statusCategory?.key == "done" }
}

/// Jira Cloud's REST API, read-only: who am I, and what is assigned to me.
struct JiraClient: Sendable {
    enum JiraError: LocalizedError {
        case refused, notFound, http(Int), notAnswer
        /// Jira said why it will not do it ("Time Spent is required").
        case rejected(String)

        var errorDescription: String? {
            switch self {
            case .rejected(let why): why
            case .refused: "Jira refused the e-mail and API token."
            case .notFound: "No Jira at this address."
            case .http(let code): "Jira answered with an error (HTTP \(code))."
            case .notAnswer: "Jira sent an answer the app does not understand."
            }
        }
    }

    let site: URL
    let email: String
    let token: String
    var session: URLSession = .current

    /// "team.atlassian.net" or a full URL.
    static func siteURL(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else { return nil }
        guard var parts = URLComponents(string: trimmed.contains("://") ? trimmed : "https://" + trimmed), parts.host != nil else { return nil }
        // The token goes in a header: never over plain http, and only to the site's root.
        parts.scheme = "https"
        parts.path = ""
        parts.query = nil
        parts.fragment = nil
        return parts.url
    }

    func get<T: Decodable>(_ path: String, query: [URLQueryItem] = []) async throws -> T {
        var components = URLComponents(url: site.appending(path: path), resolvingAgainstBaseURL: false)
        if !query.isEmpty { components?.queryItems = query }
        guard let url = components?.url else { throw JiraError.notAnswer }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Basic " + Data("\(email):\(token)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: request, delegate: AuthGuard.shared)
        Trace.note("JIRA GET \(path)")
        guard let http = response as? HTTPURLResponse else { throw JiraError.notAnswer }
        switch http.statusCode {
        case 200..<300: break
        case 401, 403: throw JiraError.refused
        case 404: throw JiraError.notFound
        default: throw JiraError.http(http.statusCode)
        }
        guard let value = try? JSONDecoder().decode(T.self, from: data) else { throw JiraError.notAnswer }
        return value
    }

    /// The account's display name: proves the address and the token.
    func me() async throws -> String {
        struct Me: Decodable { var displayName: String }
        let me: Me = try await get("rest/api/3/myself")
        return me.displayName
    }

    static let defaultFilter = "assignee = currentUser() AND statusCategory != Done ORDER BY updated DESC"

    /// The tickets a filter (JQL) finds, the ones in progress first. Without
    /// one: the open tickets assigned to the account.
    func myIssues(filter: String? = nil) async throws -> [JiraIssue] {
        struct Page: Decodable { var issues: [JiraIssue] }
        let jql = filter.flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 } ?? Self.defaultFilter
        let page: Page = try await get("rest/api/3/search/jql", query: [
            .init(name: "jql", value: jql),
            .init(name: "fields", value: "summary,status,issuetype,priority,updated,created,comment"),
            .init(name: "maxResults", value: "50"),
        ])
        return page.issues.sorted { ($0.inProgress ? 0 : 1) < ($1.inProgress ? 0 : 1) }
    }
}

/// A status a ticket can move to from where it is.
struct JiraTransition: Decodable, Identifiable, Hashable, Sendable {
    struct Target: Decodable, Hashable, Sendable {
        struct Category: Decodable, Hashable, Sendable { var key: String? }
        var name: String
        var statusCategory: Category?
    }
    /// A field the move's screen holds ("Resolution", "Comment").
    struct Field: Decodable, Hashable, Sendable {
        struct Schema: Decodable, Hashable, Sendable { var type: String? }
        struct Option: Decodable, Hashable, Sendable {
            var id: String?
            var name: String?
            var value: String?
            var label: String { name ?? value ?? id ?? "?" }
        }
        var required: Bool
        var name: String
        var schema: Schema?
        var allowedValues: [Option]?
        var hasDefaultValue: Bool?
    }
    var id: String
    var name: String
    var to: Target?
    /// Jira's own page shows a form for this move (often a comment).
    var hasScreen: Bool?
    var fields: [String: Field]?

    /// Fields the user has to fill before Jira takes the move, in a steady order.
    var requiredFields: [(id: String, field: Field)] {
        (fields ?? [:]).filter { $0.value.required && $0.value.hasDefaultValue != true && $0.key != "comment" }
            .map { (id: $0.key, field: $0.value) }.sorted { $0.field.name < $1.field.name }
    }
    /// Jira asks for something before it moves the ticket.
    var asks: Bool { hasScreen == true || !requiredFields.isEmpty }
    var commentRequired: Bool { fields?["comment"]?.required == true }
}

/// What goes with a move: a comment and the values of its screen's fields.
struct JiraMoveInput: Sendable {
    var comment = ""
    /// Field id → chosen option id, or text for a field without options.
    var values: [String: String] = [:]

    /// The POST body for /transitions.
    func body(_ transition: JiraTransition) -> [String: Any] {
        var body: [String: Any] = ["transition": ["id": transition.id]]
        var fields: [String: Any] = [:]
        for (id, value) in values where !value.isEmpty {
            let field = transition.fields?[id]
            let item: Any = field?.allowedValues == nil ? value : ["id": value]
            fields[id] = field?.schema?.type == "array" ? [item] : item
        }
        if !fields.isEmpty { body["fields"] = fields }
        let text = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { body["update"] = ["comment": [["add": ["body": JiraTicket.document(text)]]]] }
        return body
    }
}

extension JiraClient {
    func transitions(_ key: String) async throws -> [JiraTransition] {
        struct Page: Decodable { var transitions: [JiraTransition] }
        let page: Page = try await get("rest/api/3/issue/\(key)/transitions", query: [.init(name: "expand", value: "transitions.fields")])
        return page.transitions
    }
}

/// What the app shows of Jira.
struct JiraState: Equatable, Sendable {
    var issues: [JiraIssue] = []
    var error: String?
    var loaded = false
    /// When Jira last answered.
    var read: Date?
}

/// Where Jira is and who asks; the token is kept with the other tokens.
struct JiraSettings: Codable, Equatable, Sendable {
    var site: String
    var email: String
    /// The user's own filter (JQL); nil shows the open tickets assigned to them.
    var filter: String?
    var tokenKey: String { "jira:" + site.lowercased() }
}

extension AppModel {
    /// nil when Jira is not connected: everything about it then stays hidden.
    var jiraSettings: JiraSettings? {
        _ = settingsRevision
        return defaults.data(forKey: "jira").flatMap { try? JSONDecoder().decode(JiraSettings.self, from: $0) }
    }

    private func jiraClient(_ settings: JiraSettings, token: String? = nil) -> JiraClient? {
        guard let site = JiraClient.siteURL(settings.site), let token = token ?? jiraToken(settings) else { return nil }
        return JiraClient(site: site, email: settings.email, token: token, session: session)
    }

    private func jiraToken(_ settings: JiraSettings) -> String? {
        if let cached = jiraTokenCache, cached.key == settings.tokenKey { return cached.token }
        guard let token = tokenStore.token(for: settings.tokenKey) else { return nil }
        jiraTokenCache = (settings.tokenKey, token)
        return token
    }

    /// Checks the address, e-mail and token, and remembers them. Returns
    /// the account's name.
    @discardableResult
    func connectJira(site: String, email: String, token: String) async throws -> String {
        let settings = JiraSettings(site: site.trimmingCharacters(in: .whitespaces), email: email.trimmingCharacters(in: .whitespaces))
        guard let client = jiraClient(settings, token: token) else { throw JiraClient.JiraError.notFound }
        let name = try await client.me()
        try tokenStore.setToken(token, for: settings.tokenKey)
        jiraTokenCache = (settings.tokenKey, token)
        defaults.set(try? JSONEncoder().encode(settings), forKey: "jira")
        settingsRevision += 1
        await refreshJira()
        return name
    }

    func disconnectJira() {
        if let settings = jiraSettings { try? tokenStore.setToken(nil, for: settings.tokenKey) }
        jiraTokenCache = nil
        defaults.removeObject(forKey: "jira")
        settingsRevision += 1
        jira = JiraState()
    }

    func refreshJira() async {
        guard let settings = jiraSettings else { return }
        guard let client = jiraClient(settings) else {
            let state = JiraState(issues: jira.issues, error: "The Jira token is missing: connect again in Settings.", loaded: true)
            if jira != state { jira = state }
            return
        }
        var state = jira
        do {
            state.issues = try await client.myIssues(filter: settings.filter)
            state.error = nil
            // News is judged on the open tickets assigned to the user, whatever the card shows.
            let assigned = settings.filter == nil ? state.issues : ((try? await client.myIssues()) ?? [])
            await announceJira(assigned, client: client)
        } catch where error.isCancellation {
            // Not an answer from Jira: the read was stopped (the Inbox closed
            // before it finished). Keep what the card shows.
            return
        } catch {
            state.error = error.localizedDescription
        }
        state.loaded = true
        if state.error == nil { state.read = .now }
        if jira != state { jira = state }
    }

    /// Changes which tickets are shown (JQL); empty goes back to the default.
    func setJiraFilter(_ text: String) async {
        guard var settings = jiraSettings else { return }
        let filter = text.trimmingCharacters(in: .whitespacesAndNewlines)
        settings.filter = filter.isEmpty ? nil : filter
        defaults.set(try? JSONEncoder().encode(settings), forKey: "jira")
        settingsRevision += 1
        await refreshJira()
    }

    func transitions(for issue: JiraIssue) async -> [JiraTransition] {
        guard let settings = jiraSettings, let client = jiraClient(settings) else { return [] }
        return (try? await client.transitions(issue.key)) ?? []
    }

    func jiraURL(_ issue: JiraIssue) -> URL? {
        jiraSettings.flatMap { JiraClient.siteURL($0.site) }?.appending(path: "browse/\(issue.key)")
    }

    /// Branches checked out and the user's pull requests that name the ticket.
    func work(for issue: JiraIssue) -> (branches: [(repo: ForgeRepo, branch: String)], pulls: [MyPull]) {
        let key = issue.key.lowercased()
        var branches: [(ForgeRepo, String)] = []
        for repo in repos {
            if let branch = clone(of: repo)?.branch, branch.lowercased().contains(key) { branches.append((repo, branch)) }
        }
        return (branches.map { (repo: $0.0, branch: $0.1) }, myPulls.filter { $0.title.lowercased().contains(key) })
    }
}

// MARK: - One ticket, in the app's own window

extension AppModel {
    private var jiraNow: JiraClient? { jiraSettings.flatMap { jiraClient($0) } }

    func ticket(_ key: String) async throws -> JiraTicket {
        guard let client = jiraNow else { throw JiraClient.JiraError.notFound }
        // Who "me" is: for "Assign to me" and the user's own comments.
        if jiraAccountID == nil { jiraAccountID = try? await client.myAccountID() }
        return try await client.ticket(key)
    }

    func ticketTransitions(_ key: String) async -> [JiraTransition] {
        guard let client = jiraNow else { return [] }
        return (try? await client.transitions(key)) ?? []
    }

    /// People the ticket may be handed to; `query` matches names and e-mails.
    func jiraAssignable(_ key: String, query: String) async -> [JiraUser] {
        guard let client = jiraNow else { return [] }
        return (try? await client.assignable(key, query: query)) ?? []
    }

    /// Reads Jira again after a change: at once, and once more a few
    /// seconds later, when its search has caught up with the change.
    func settleJira() {
        Task {
            await refreshJira()
            try? await Task.sleep(for: .seconds(4))
            await refreshJira()
        }
    }

    /// The dashboard shows what the ticket window just read, before Jira's
    /// search catches up.
    func jiraTicketRead(_ ticket: JiraTicket) {
        guard let index = jira.issues.firstIndex(where: { $0.key == ticket.key }) else { return }
        var issue = jira.issues[index]
        issue.fields.summary = ticket.summary
        issue.fields.status = .init(name: ticket.status, statusCategory: .init(key: ticket.statusCategory))
        if let priority = ticket.priority { issue.fields.priority = .init(name: priority) }
        if issue != jira.issues[index] { jira.issues[index] = issue }
    }

    func jiraPriorities() async -> [String] {
        guard let client = jiraNow else { return [] }
        return (try? await client.priorities()) ?? []
    }

    /// Does one change in Jira. Returns Jira's reason when it refuses
    /// (a field the workflow wants first, for one), nil when it worked.
    func jira(_ what: String, _ work: (JiraClient) async throws -> Void) async -> String? {
        guard let client = jiraNow else { return "Jira is not connected." }
        do {
            try await work(client)
            toast(what)
            settleJira()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    var notifyJira: Bool {
        get { _ = settingsRevision; return defaults.object(forKey: "notifyJira") as? Bool ?? true }
        set { guard newValue != notifyJira else { return }; defaults.set(newValue, forKey: "notifyJira"); settingsRevision += 1 }
    }

    /// Tells the user what changed among their tickets since the last look:
    /// assigned, commented by someone else, closed by someone else.
    func announceJira(_ assigned: [JiraIssue], client: JiraClient) async {
        let old = defaults.data(forKey: "jiraSeen").flatMap { try? JSONDecoder().decode([String: JiraWatch.Seen].self, from: $0) }
        if jiraAccountID == nil { jiraAccountID = try? await client.myAccountID() }
        let events = JiraWatch.events(old: old, now: assigned, me: jiraAccountID)
        defaults.set(try? JSONEncoder().encode(JiraWatch.snapshot(assigned)), forKey: "jiraSeen")
        guard notifyJira else { return }
        for event in events {
            switch event {
            case .assigned(let key, let summary, let new):
                Notifier.shared.postTicket(id: "jira:assigned:\(key)", title: new ? "New ticket for you · \(key)" : "Assigned to you · \(key)", body: summary, key: key)
            case .commented(let key, let summary, let who):
                Notifier.shared.postTicket(id: "jira:comment:\(key):\(Date.now.timeIntervalSince1970)", title: "\(who) commented · \(key)", body: summary, key: key)
            case .gone(let key):
                // Closed by someone else is news; closed by the user, or handed on, is not.
                guard let ticket = try? await client.ticket(key), ticket.done, ticket.statusChangedByID != jiraAccountID else { continue }
                Notifier.shared.postTicket(id: "jira:closed:\(key)", title: "\(ticket.statusChangedBy ?? "Someone") closed your ticket · \(key)",
                                           body: "\(ticket.summary) is now \(ticket.status).", key: key)
            }
        }
    }
}
