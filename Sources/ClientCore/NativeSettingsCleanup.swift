import Foundation

/// Settings deletion never doubles as disposal of saved native work or a
/// lifecycle operation. The original bytes remain the caller's write witness.
public enum NativeSettingsCleanup {
    public enum Refusal: Error { case savedWork }
    public static func validate(journal: Data?, dismissals: Data?, hasHandoff: Bool) throws {
        let replies = try journal.map { try JSONDecoder().decode(Journal.self, from: $0) } ?? Journal()
        let notices = try dismissals.map { try JSONDecoder().decode(SharedDismissals.self, from: $0) } ?? SharedDismissals()
        guard replies.replies.allSatisfy({ $0.status == "accepted" }), replies.composerDraft == nil,
              notices.entries.allSatisfy(\.accepted), !hasHandoff else { throw Refusal.savedWork }
    }
}
