/// Only the gateway extends its 20-second deadline. No chat activity is required.
struct WorkspaceLease {
    static let regularDelay = 5
    private(set) var delay = regularDelay

    /// False retires this socket. Check the login afresh before reconnecting.
    mutating func shouldRenewAgain(status: Int?) -> Bool {
        switch status ?? 0 {
        case 204:
            delay = Self.regularDelay
        case 300..<400, 401, 403, 404:
            return false
        default:
            // Two four-second timeouts still leave room for another attempt.
            delay = delay == Self.regularDelay ? 1 : 2
        }
        return true
    }
}
