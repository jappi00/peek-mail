import Foundation
import MailCore
import Observation

/// Results of the online checks per history item, so they survive switching tabs. Kept for the session only.
@MainActor
@Observable
final class OnlineCheckStore {
    static let shared = OnlineCheckStore()

    enum State {
        case running
        case done(OnlineReport)
    }

    private(set) var states: [UUID: State] = [:]

    func report(for id: UUID) -> OnlineReport? {
        if case .done(let report) = states[id] { return report }
        return nil
    }

    func run(for id: UUID, input: OnlineChecks.Input) {
        states[id] = .running
        Task {
            let report = await OnlineChecks.run(input, resolver: SystemDNSResolver())
            states[id] = .done(report)
        }
    }
}
