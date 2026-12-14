// Compile with Kraken/WorkspaceLease.swift. No network connection is required.
@main
struct LeaseSchedule {
    static func main() {
        var lease = WorkspaceLease()
        for _ in 0..<720 {
            precondition(lease.delay == 5)
            precondition(lease.shouldRenewAgain(status: 204))
        }
        print("PASS  One simulated idle hour, 720 regular renewals without a chat action.")
        var elapsed = lease.delay
        for failure: Int? in [nil, 503] {
            elapsed += 4
            precondition(lease.shouldRenewAgain(status: failure))
            elapsed += lease.delay
        }
        precondition(elapsed == 16 && elapsed < 20)
        precondition(lease.shouldRenewAgain(status: 204) && lease.delay == 5)
        print("PASS  Two slow failures, third attempt at 16s. Success resets the cadence.")
        for failure in [500, 502, 503, 504] {
            precondition(lease.shouldRenewAgain(status: failure))
            precondition(lease.delay == (failure == 500 ? 1 : 2))
        }
        for denied in [302, 307, 401, 403, 404] {
            var fresh = WorkspaceLease()
            precondition(!fresh.shouldRenewAgain(status: denied))
        }
        print("PASS  Retry delay bounded. Redirects, denial and a missing lease retire that socket.")
    }
}
