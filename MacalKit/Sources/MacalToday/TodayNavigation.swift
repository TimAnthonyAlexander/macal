import Foundation
import MacalCore

/// Keyboard movement through the Today view's two columns, and how a message opened from it is
/// found in its folder.
public enum TodayNavigation {
    public enum Move: Sendable {
        case up, down, left, right
    }

    /// The row highlighted after `move`. Up and down stay in the column and stop at its ends;
    /// left and right go to the nearest non-empty column on that side, at the same position or
    /// its last row. With nothing highlighted (or a row that is gone), any move starts at the
    /// first row of the first non-empty column. Nil when every column is empty.
    public static func target(
        after move: Move, from current: String?, columns: [[String]]
    ) -> String? {
        guard let current, let position = position(of: current, in: columns) else {
            return columns.first { !$0.isEmpty }?.first
        }
        let column = columns[position.column]
        switch move {
        case .up:
            return column[max(position.row - 1, 0)]
        case .down:
            return column[min(position.row + 1, column.count - 1)]
        case .left, .right:
            let step = move == .left ? -1 : 1
            var index = position.column + step
            while columns.indices.contains(index) {
                let other = columns[index]
                if !other.isEmpty { return other[min(position.row, other.count - 1)] }
                index += step
            }
            return current
        }
    }

    private static func position(of id: String, in columns: [[String]]) -> (column: Int, row: Int)? {
        for (column, ids) in columns.enumerated() {
            if let row = ids.firstIndex(of: id) { return (column, row) }
        }
        return nil
    }

    /// The search that lists `message` in its folder when it is older than the loaded rows:
    /// its sender (`from:anna@example.com`), else its subject. Nil when it has neither.
    public static func searchText(locating message: MessageSummary) -> String? {
        if let address = message.from.first.map({ MeetingPeople.normalized($0.address) }),
           !address.isEmpty, !address.contains(where: { $0.isWhitespace || $0 == "\"" }) {
            return "from:\(address)"
        }
        let subject = message.subject
            .replacingOccurrences(of: "\"", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return subject.isEmpty ? nil : "subject:\"\(subject)\""
    }
}
