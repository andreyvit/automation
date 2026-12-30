import Foundation

/// Freeze the wire payload as well as the user's words. Rebuilding the header
/// after restart could change the request under the same idempotency key.
struct VoiceOutboxItem: Codable, Sendable, Equatable {
    let commandId, messageId, text, wrappedText, routeId: String
    let createdAt: Date
    var failure: String? = nil
    var retryable: Bool? = nil
    var rejectionCount: Int? = nil
    var retryAfter: Date? = nil

    // Swift String equality accepts canonically equivalent Unicode, but the
    // server checks the original bytes. Only delivery status may change on retry.
    func sameSubmission(as other: Self) -> Bool {
        commandId == other.commandId && messageId == other.messageId && createdAt == other.createdAt &&
            routeId.utf8.elementsEqual(other.routeId.utf8) && text.utf8.elementsEqual(other.text.utf8) &&
            wrappedText.utf8.elementsEqual(other.wrappedText.utf8)
    }
}
