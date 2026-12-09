import Foundation
import MacalCore
import MacalIMAP

/// Server-side search for `MailLibrary.searchServer`. Per account, one UID SEARCH per folder
/// of the scope (X-GM-RAW on Gmail), then the hits that are not cached are fetched with
/// `IMAPUIDSetSession` and stored next to the cached window, with their previews. Read-only:
/// EXAMINE, summaries and partial BODY.PEEK fetches.
struct ServerSearcher: Sendable {
    let store: MailStore
    let sessions: MailSessionPool
    let accounts: any AccountRepository

    func search(_ query: SearchQuery, limit: Int) async throws -> [MessageSummary] {
        let parsed = query.parsed
        guard !parsed.isEmpty, limit > 0 else { return [] }
        let known = try accounts.allAccounts()
        var targets: [(MailAccount, [String])] = []
        for account in known {
            let folders = try await store.storedFolders(accountID: account.id).map(\.folder)
            let paths = Self.folderPaths(for: query.scope, account: account, folders: folders)
            if !paths.isEmpty { targets.append((account, paths)) }
        }

        // Accounts in parallel (each has its own session); one failing account does not hide
        // the others' hits. Only when every account failed is the error thrown.
        let outcomes = await withTaskGroup(of: Result<[MessageSummary], any Error>.self) { group in
            for (account, paths) in targets {
                group.addTask {
                    do {
                        return .success(try await search(parsed, account: account, paths: paths, limit: limit))
                    } catch {
                        return .failure(error)
                    }
                }
            }
            var outcomes: [Result<[MessageSummary], any Error>] = []
            for await outcome in group { outcomes.append(outcome) }
            return outcomes
        }
        var hits: [MessageSummary] = []
        var firstError: (any Error)?
        for outcome in outcomes {
            switch outcome {
            case .success(let found): hits += found
            case .failure(let error): firstError = firstError ?? error
            }
        }
        if hits.isEmpty, let firstError { throw firstError }
        return hits.sorted { $0.date != $1.date ? $0.date > $1.date : $0.id < $1.id }
    }

    private func search(
        _ query: ParsedSearchQuery, account: MailAccount, paths: [String], limit: Int
    ) async throws -> [MessageSummary] {
        let gmail = ProviderQuirks.isGmail(account)
        let criteria = gmail ? [IMAPSearchCriterion.gmailRaw(GmailSearch.raw(query))] : ServerSearchCriteria.imap(query)
        guard !criteria.isEmpty else { return [] }
        let syncer = FolderSyncer(store: store, sessions: sessions, pageSize: limit)
        var hits: [MessageSummary] = []
        for path in paths {
            try Task.checkCancellation()
            let found: (uidValidity: UInt32, uids: [UInt32])?
            do {
                found = try await sessions.withSession(account) { session in
                    guard let session = session as? any IMAPSearchSession else { return nil }
                    return try await session.searchUIDs(in: path, matching: criteria)
                }
            } catch IMAPError.commandFailed {
                // The server refused this folder (or the search); the other folders still count.
                continue
            }
            guard let found, !found.uids.isEmpty,
                  try await store.folder(accountID: account.id, path: path)?.uidValidity == found.uidValidity
            else { continue }
            let newest = Array(found.uids.sorted(by: >).prefix(limit))
            let cached = Set(try await store.cachedSummaries(
                accountID: account.id, path: path, uidValidity: found.uidValidity, uids: newest
            ).map(\.uid))
            let missing = newest.filter { !cached.contains($0) }
            if !missing.isEmpty {
                let summaries = try await syncer.fetchSummaries(path: path, account: account, uids: missing)
                    .filter { $0.uidValidity == found.uidValidity }
                try await store.applySync(
                    accountID: account.id, path: path, uidValidity: found.uidValidity, upserting: summaries)
                try await syncer.fillPreviews(
                    path: path, account: account, uidValidity: found.uidValidity, among: summaries.map(\.uid))
            }
            var results = try await store.cachedSummaries(
                accountID: account.id, path: path, uidValidity: found.uidValidity, uids: newest)
            // IMAP has no attachment search; the summaries know.
            if query.hasAttachment { results = results.filter(\.hasAttachments) }
            hits += results
        }
        return hits
    }

    /// The folders searched for `scope` in one account: the folder itself; the account's
    /// folders of the role; for all mail, Gmail's All Mail, elsewhere every selectable folder
    /// except Trash and Junk.
    static func folderPaths(for scope: SearchScope, account: MailAccount, folders: [MailFolder]) -> [String] {
        let selectable = folders.filter(\.isSelectable)
        switch scope {
        case .folder(let id):
            guard let (accountID, path) = GRDBMailLibrary.parseFolderID(id), accountID == account.id,
                  selectable.contains(where: { $0.path == path })
            else { return [] }
            return [path]
        case .role(let role):
            return selectable.filter { $0.role == role }.map(\.path)
        case .allMail:
            if ProviderQuirks.isGmail(account), let all = selectable.first(where: { $0.role == .all }) {
                return [all.path]
            }
            return selectable.filter { $0.role != .trash && $0.role != .junk }.map(\.path)
        }
    }
}

/// IMAP SEARCH criteria for a parsed query. `has:attachment` has no IMAP equivalent and is
/// applied to the fetched summaries instead.
enum ServerSearchCriteria {
    static func imap(_ query: ParsedSearchQuery) -> [IMAPSearchCriterion] {
        var criteria: [IMAPSearchCriterion] = []
        criteria += query.terms.map { .text($0.text) }
        criteria += query.from.map { .from($0.text) }
        criteria += query.to.map { .to($0.text) }
        criteria += query.subject.map { .subject($0.text) }
        if query.isUnread { criteria.append(.unseen) }
        if query.isFlagged { criteria.append(.flagged) }
        if let before = query.before { criteria.append(.before(before)) }
        if let after = query.after { criteria.append(.since(after)) }
        return criteria
    }
}

/// Gmail search syntax (X-GM-RAW) for a parsed query.
enum GmailSearch {
    static func raw(_ query: ParsedSearchQuery) -> String {
        var parts: [String] = query.terms.map { value($0) }
        parts += query.from.map { "from:" + value($0) }
        parts += query.to.map { "to:" + value($0) }
        parts += query.subject.map { "subject:" + value($0) }
        if query.hasAttachment { parts.append("has:attachment") }
        if query.isUnread { parts.append("is:unread") }
        if query.isFlagged { parts.append("is:starred") }
        if let before = query.before { parts.append("before:" + day(before)) }
        if let after = query.after { parts.append("after:" + day(after)) }
        return parts.joined(separator: " ")
    }

    /// Quoted when typed in quotes or when it holds a space; inner quotes are dropped.
    private static func value(_ term: SearchTerm) -> String {
        let text = term.text.replacingOccurrences(of: "\"", with: "")
        return term.isQuoted || text.contains(where: \.isWhitespace) ? "\"\(text)\"" : text
    }

    private static func day(_ day: SearchDay) -> String {
        String(format: "%04d/%02d/%02d", day.year, day.month, day.day)
    }
}
