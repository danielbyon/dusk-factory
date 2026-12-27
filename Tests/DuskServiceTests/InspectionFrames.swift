@testable import DuskInterface
@testable import DuskService
import Foundation
import Testing

extension ServiceFaults {
    @Test func inspectionAcrossTheFrameBoundaryAndRestart() throws {
        let fixture = try RunningFixture()
        let service = try fixture.start()
        let admission = try fixture.admit()
        let accepted = try fixture.inspect()
        let task = try #require(accepted.reviews.first?.task)
        // Keep historical authority and a separate pending selection in the same project.
        try fixture.send("project register", ["1", fixture.source.settingsFile.path])
        try fixture.source.updatePull(number: 8)
        try fixture.source.updateLinks(number: 8)
        try fixture.source.updateIssue(number: 22)
        let requirement = Requirement(issue: "example/review#23", result: "Independent evidence")
        let pending = Candidate(item: "https://github.com/example/review/pull/8", requirements: [requirement])
        try fixture.change("select", Choice(expected: fixture.inspect().expected, project: "review", candidate: pending))
        let initial = try fixture.inspect()
        try #require(initial.pending.count == 1 && initial.managedCount == 1)
        let expiry = Int64(Date().timeIntervalSince1970) + 3600
        var expected = initial.expected
        var receipts: [Reply] = []
        var ids = initial.grants.map(\.id)
        var scopes: [Scope] = []

        func checkViews(large: Bool, paused: Bool) throws {
            let views: [(String, UUID?)] = [("status", nil), ("authority", nil),
                                            ("authority", task.id), ("task show", task.id)]
            var cutoff: Int?
            for (name, id) in views {
                let view = try fixture.inspect(name, id)
                if let cutoff { #expect(view.revision == cutoff) }
                cutoff = view.revision
                #expect(view.paused == paused)
                #expect(view.grants.map(\.id) == ids)
                #expect(view.permissions.map(\.grant) == ids)
                #expect(view.grants.suffix(scopes.count).map(\.scope) == scopes)
                #expect(view.uses == accepted.uses)
                #expect(view.reviews.first?.task == task)
                #expect(view.pending.count == (id == nil ? 1 : 0))
                #expect(view.permissions.first?.holdsForNewUse.contains("Settings changed") == true)
                #expect((view.grants.last?.revokedAt != nil) == paused)
                let reply = try Reply(.inspection, "Committed portfolio view.", revision: view.revision,
                                      payload: Wire.encode(view))
                let bytes = try Wire.encode(reply).count + 32
                print("Inspection frame bytes before splitting", name, id != nil, bytes, "at", view.revision)
                #expect((bytes > 8 * 1024 * 1024) == large)
            }
            for decision in [admission, receipts.first, receipts.last].compactMap({ $0 }) {
                let request = try #require(decision.requestID)
                #expect(try fixture.receipt(request) == decision)
            }
        }

        for index in 1...25 {
            let text = String(index) + String(repeating: "x", count: 248 * 1024)
            var item = fixture.source.candidate
            item.requirements = [Requirement(issue: "example/review#22", result: text)]
            let scope = SelectionScope(project: "review", candidates: [item], exclusions: [])
            let permission = Permission(expected: expected, scope: scope, validUntil: expiry, useLimit: 1)
            try #require(Wire.encode(permission).count < 256 * 1024)
            let receipt = try fixture.change("authorize-selection", permission)
            try #require(receipt.kind == .committed)
            receipts.append(receipt)
            ids.append(try #require(receipt.reference.flatMap(UUID.init(uuidString:))))
            scopes.append(.selection(scope))
            expected = Preconditions(history: expected.history, settings: expected.settings,
                                     authority: expected.authority + 1)
            if index == 24 { try checkViews(large: false, paused: false) }
        }
        try checkViews(large: true, paused: false)
        // Neither restriction needs to fetch or encode an inspection first.
        try fixture.send("pause")
        let revoked = try fixture.change("revoke", Revocation(grant: #require(ids.last)))
        #expect(try service.wait(stopping: true).status == 0)
        let restarted = try fixture.start()
        try checkViews(large: true, paused: true)
        #expect(try fixture.receipt(#require(revoked.requestID)) == revoked)
        #expect(try restarted.wait(stopping: true).status == 0)
        try fixture.checkNoWorker()
    }
}

extension ProtocolChecks {
    @Test func authenticatedFragmentsRequireCompletionAndOrder() throws {
        let prefix = OwnerChannel.randomBytes() + OwnerChannel.randomBytes()
        let key = OwnerChannel.randomBytes()
        let limit = 8 * 1024 * 1024
        let overhead = try Wire.encode(Reply(.inspection, "")).count + 32
        func signedFrames(_ size: Int) throws -> [Data] {
            let view = Reply(.inspection, String(repeating: "a", count: size - overhead))
            var frames: [Data] = []
            try OwnerChannel.writeResponse(view, prefix: prefix, key: key) { frames.append($0) }
            return frames
        }
        func size(_ frames: [Data], read: Bool = true) throws -> Int {
            var iterator = frames.makeIterator()
            let reply = try OwnerChannel.readResponse(prefix: prefix, key: key, readsOnly: read) {
                guard let frame = iterator.next() else { throw DuskError.unavailable }
                return frame
            }
            return reply.message.utf8.count + overhead
        }
        let exact = try signedFrames(limit)
        #expect(exact.map(\.count) == [limit])
        #expect(try size(exact) == limit)
        // A mutation receipt must still fit one frame. Never send it piecemeal.
        let oversized = Reply(.committed, String(repeating: "x", count: limit))
        #expect(throws: DuskError.invalidInput) {
            try OwnerChannel.writeResponse(oversized, prefix: prefix, key: key) { _ in
                Issue.record("An oversized mutation receipt was sent.")
            }
        }
        let split = try signedFrames(limit + 1)
        try #require(split.count == 2 && split.allSatisfy { $0.count <= limit })
        #expect(try size(split) == limit + 1)
        #expect(throws: DuskError.invalidInput) { try size(split, read: false) }
        #expect(throws: DuskError.unavailable) { try size([split[0]]) }
        #expect(throws: DuskError.unauthorized) { try size([split[1], split[0]]) }
        #expect(throws: DuskError.unauthorized) { try size([split[0], split[0], split[1]]) }
        var damaged = split[1]
        damaged[damaged.startIndex] ^= 1
        #expect(throws: DuskError.unauthorized) { try size([split[0], damaged]) }
    }
}
