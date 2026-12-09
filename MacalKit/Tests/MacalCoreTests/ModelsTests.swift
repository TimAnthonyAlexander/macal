import Foundation
import Testing
@testable import MacalCore

@Test func folderIDCombinesAccountAndPath() {
    let accountID = UUID()
    let folder = MailFolder(
        accountID: accountID, path: "INBOX", displayName: "Inbox",
        delimiter: "/", role: .inbox, isSelectable: true
    )
    #expect(folder.id == "\(accountID.uuidString)|INBOX")
}
