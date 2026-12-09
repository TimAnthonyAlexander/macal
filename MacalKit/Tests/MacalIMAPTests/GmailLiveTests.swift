import Foundation
import MacalCore
import Testing
@testable import MacalIMAP

/// Read-only tests against a real Gmail account. Run with `MACAL_LIVE_TESTS=1`.
/// They only LIST, STATUS, EXAMINE, UID SEARCH and UID FETCH (BODY.PEEK), so nothing on the
/// server changes.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["MACAL_LIVE_TESTS"] == "1"))
struct GmailLiveTests {
    /// The Gmail test account, from `MACAL_LIVE_GMAIL_USER`.
    static let username = ProcessInfo.processInfo.environment["MACAL_LIVE_GMAIL_USER"] ?? ""
    /// Its app password: `MACAL_LIVE_GMAIL_PASSWORD_FILE`, or the gitignored
    /// `credentials/live-gmail-app-password.txt` at the repository root.
    static let passwordFile: URL = ProcessInfo.processInfo.environment["MACAL_LIVE_GMAIL_PASSWORD_FILE"]
        .map { URL(fileURLWithPath: $0) }
        ?? URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // MacalIMAPTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // MacalKit
            .deletingLastPathComponent()  // repository root
            .appendingPathComponent("credentials/live-gmail-app-password.txt")

    static func password() throws -> String {
        let raw = try String(contentsOf: passwordFile, encoding: .utf8)
        return raw.filter { !$0.isWhitespace }
    }

    static var account: MailAccount {
        MailAccount(
            displayName: "Gmail live test",
            emailAddress: username,
            username: username,
            auth: .password,
            imap: ServerEndpoint(host: "imap.gmail.com", port: 993, security: .tls),
            smtp: ServerEndpoint(host: "smtp.gmail.com", port: 465, security: .tls)
        )
    }

    private func connect() async throws -> any IMAPSession {
        try await NIOIMAPSessionFactory().connect(account: Self.account, credential: .password(Self.password()))
    }

    @Test func foldersAndStatus() async throws {
        let session = try await connect()
        do {
            let folders = try await session.listFolders()
            let inbox = try #require(folders.first { $0.path == "INBOX" })
            #expect(inbox.role == .inbox)
            #expect(inbox.displayName == "Inbox")
            let sent = try #require(folders.first { $0.path == "[Gmail]/Sent Mail" })
            #expect(sent.role == .sent)
            #expect(sent.displayName == "Sent Mail")
            #expect(folders.first { $0.path == "[Gmail]" }?.isSelectable == false)
            let assigned = folders.map(\.role).filter { $0 != .none }
            #expect(assigned.count == Set(assigned).count)

            let status = try await session.status(of: "INBOX")
            #expect(status.uidValidity > 0)
            #expect(status.uidNext > 0)
            #expect(status.messageCount >= 0)
            #expect(status.unseenCount <= status.messageCount)
        } catch {
            await session.logout()
            throw error
        }
        await session.logout()
    }

    @Test func summariesAndRawMessage() async throws {
        let session = try await connect()
        do {
            let status = try await session.status(of: "INBOX")
            try #require(status.messageCount > 0, "INBOX is empty; nothing to fetch.")
            let newest = status.uidNext - 1
            let lower = newest > 20 ? newest - 19 : 1

            let summaries = try await session.fetchSummaries(in: "INBOX", uids: lower...newest)
            #expect(!summaries.isEmpty)
            #expect(summaries.map(\.uid) == summaries.map(\.uid).sorted())
            #expect(summaries.allSatisfy { $0.uidValidity == status.uidValidity })
            #expect(summaries.allSatisfy { (lower...newest).contains($0.uid) })
            #expect(summaries.allSatisfy { $0.size > 0 })
            #expect(summaries.allSatisfy { !$0.from.isEmpty })
            #expect(summaries.allSatisfy { $0.date > Date(timeIntervalSince1970: 946_684_800) })
            #expect(summaries.allSatisfy { !($0.messageID?.hasPrefix("<") ?? false) })

            // A range wider than the direct-fetch span goes through UID SEARCH and chunked fetches.
            let wideLower = newest > 1_500 ? newest - 1_500 : 1
            let wide = try await session.fetchSummaries(in: "INBOX", uids: wideLower...newest)
            #expect(wide.map(\.uid) == wide.map(\.uid).sorted())
            #expect(Set(summaries.map(\.uid)).isSubset(of: Set(wide.map(\.uid))))

            // Calls from concurrent tasks are serialized on the one connection.
            async let concurrentStatus = session.status(of: "INBOX")
            async let concurrentFolders = session.listFolders()
            async let concurrentSummaries = session.fetchSummaries(in: "INBOX", uids: lower...newest)
            let (statusAgain, foldersAgain, summariesAgain) = try await (concurrentStatus, concurrentFolders, concurrentSummaries)
            #expect(statusAgain.uidValidity == status.uidValidity)
            #expect(!foldersAgain.isEmpty)
            #expect(summariesAgain.map(\.uid) == summaries.map(\.uid))

            // A range past UIDNEXT returns nothing and does not fail.
            let beyond = try await session.fetchSummaries(in: "INBOX", uids: (status.uidNext + 1_000)...(status.uidNext + 1_010))
            #expect(beyond.isEmpty)

            let newestUID = try #require(summaries.last?.uid)
            let raw = try await session.fetchRawMessage(in: "INBOX", uid: newestUID)
            #expect(!raw.isEmpty)
            let head = String(decoding: raw.prefix(2_000), as: UTF8.self)
            let firstLine = head.split(separator: "\r\n", maxSplits: 1).first.map(String.init) ?? ""
            #expect(firstLine.range(of: #"^[!-9;-~]+:"#, options: .regularExpression) != nil)
            #expect(raw.count == summaries.last?.size)

            // Fetching after a fetch must leave the message unread status alone: the summary
            // flags are re-read and compared.
            let again = try await session.fetchSummaries(in: "INBOX", uids: newestUID...newestUID)
            #expect(again.first?.flags == summaries.last?.flags)

            // FLAGS-only fetch of the same window: same UIDs, same flags.
            let flags = try await session.fetchFlags(in: "INBOX", uids: lower...newest)
            #expect(Set(flags.keys) == Set(summaries.map(\.uid)))
            #expect(summaries.allSatisfy { flags[$0.uid] == $0.flags })
            let wideFlags = try await session.fetchFlags(in: "INBOX", uids: wideLower...newest)
            #expect(Set(wideFlags.keys) == Set(wide.map(\.uid)))
            #expect(try await session.fetchFlags(in: "INBOX", uids: (status.uidNext + 1_000)...(status.uidNext + 1_010)).isEmpty)
        } catch {
            await session.logout()
            throw error
        }
        await session.logout()
    }

    /// UID SEARCH UNSEEN on INBOX, then a few of its UIDs fetched by UID set: every one comes
    /// back without \Seen, and fetching did not change that. With nothing unread only the empty
    /// SEARCH reply is checked.
    @Test func searchUnseenAndFetchByUIDSet() async throws {
        let session = try await connect()
        let connection = try #require(session as? IMAPConnection)
        do {
            let folder = "INBOX"
            let status = try await session.status(of: folder)
            let unseen = try await session.searchUnseen(in: folder)
            #expect(unseen == unseen.sorted())
            #expect(Set(unseen).count == unseen.count)
            #expect(unseen.count == status.unseenCount)
            #expect(unseen.allSatisfy { $0 > 0 && $0 < status.uidNext })
            print("searchUnseen: \(unseen.count) unseen in \(folder) (STATUS UNSEEN \(status.unseenCount))")
            guard !unseen.isEmpty else { await session.logout(); return }

            // Oldest and newest few, so the set is sparse.
            let sample = Array(Set(unseen.prefix(3) + unseen.suffix(3))).sorted()
            let summaries = try await connection.fetchSummaries(in: folder, uidSet: sample)
            #expect(summaries.map(\.uid) == sample)
            #expect(summaries.allSatisfy { !$0.flags.contains(.seen) && $0.uidValidity == status.uidValidity })
            let flags = try await connection.fetchFlags(in: folder, uidSet: sample)
            #expect(Set(flags.keys) == Set(sample))
            #expect(flags.values.allSatisfy { !$0.contains(.seen) })
        } catch {
            await session.logout()
            throw error
        }
        await session.logout()
    }

    /// Previews of the newest 10 INBOX messages are non-empty; the newest 200 are timed. Flags
    /// are compared before and after, so the partial fetches provably did not set \Seen.
    @Test(.timeLimit(.minutes(2))) func previewsOfNewestMessages() async throws {
        let session = try await connect()
        let connection = try #require(session as? IMAPConnection)
        do {
            let folder = "INBOX"
            let status = try await session.status(of: folder)
            try #require(status.messageCount > 0, "INBOX is empty; nothing to fetch.")
            let newest = status.uidNext - 1
            let flagsBefore = try await session.fetchFlags(in: folder, uids: (newest > 3_000 ? newest - 3_000 : 1)...newest)
            let newestUIDs = Array(flagsBefore.keys.sorted().suffix(200))

            let start = ContinuousClock.now
            let previews = try await connection.fetchPreviews(in: folder, uidValidity: status.uidValidity, uids: newestUIDs)
            let elapsed = ContinuousClock.now - start

            let newestTen = newestUIDs.suffix(10)
            for uid in newestTen {
                let preview = try #require(previews[uid], "no preview for UID \(uid)")
                #expect(!preview.isEmpty, "empty preview for UID \(uid)")
                #expect(preview.count <= 200)
                #expect(!preview.contains("\u{FFFD}"), "UID \(uid): \(preview)")
            }
            #expect(Set(previews.keys) == Set(newestUIDs))
            let empty = previews.values.filter(\.isEmpty).count
            print("Previews: \(previews.count) of \(newestUIDs.count) INBOX messages in \(elapsed), \(empty) empty")
            for uid in newestTen.reversed() { print("  \(uid): \(previews[uid] ?? "-")") }

            let flagsAfter = try await session.fetchFlags(in: folder, uids: newestUIDs.first!...newestUIDs.last!)
            #expect(newestUIDs.allSatisfy { flagsAfter[$0] == flagsBefore[$0] })
        } catch {
            await session.logout()
            throw error
        }
        await session.logout()
    }

    /// The largest message over 2 MB in All Mail, fetched whole. Skips if there is none.
    @Test(.timeLimit(.minutes(5))) func largestMessage() async throws {
        let session = try await connect()
        let connection = try #require(session as? IMAPConnection)
        do {
            let folder = "[Gmail]/All Mail"
            let candidates = try await connection.uidsOfMessages(largerThan: 2_000_000, in: folder)
            guard !candidates.isEmpty else {
                print("Large message: none over 2 MB in \(folder); skipped.")
                await session.logout()
                return
            }
            let summaries = try await connection.fetchSummaries(in: folder, uids: candidates.first!...candidates.last!)
                .filter { candidates.contains($0.uid) }
            let largest = try #require(summaries.max { $0.size < $1.size })
            let start = ContinuousClock.now
            let raw = try await connection.fetchRawMessage(in: folder, uid: largest.uid)
            let elapsed = ContinuousClock.now - start
            #expect(raw.count == largest.size)
            print("Large message: \(candidates.count) over 2 MB; largest UID \(largest.uid), \(largest.size) bytes, fetched in \(elapsed)")
            // Still read-only: the flags did not change.
            let after = try await connection.fetchFlags(in: folder, uids: largest.uid...largest.uid)
            #expect(after[largest.uid] == largest.flags)
        } catch {
            await session.logout()
            throw error
        }
        await session.logout()
    }
}
