import DuskInterface
import Foundation
import GRDB

/// Keep the committed review and its receipt references together. An admission,
/// a readiness check or an assignment intent supplies no execution time or verdict.
struct ReportingSnapshot: Sendable {
    struct Reference {
        let revision: Int
        let request: UUID
        let observedAt: Int64
        let sourceRevision: Int
        let task: UUID?
        let selection: UUID?
        let rechecked: [UUID]
        let gap: DuskError?
    }

    let history: UUID
    let revision: Int
    let dispatchPaused: Bool
    let reviews: [Inspection.Review]
    let pending: [Inspection.Coverage]
    let evidence: [Reference]
    let report: ReportProjection
}

extension Portfolio {
    func reportingSnapshot(
        now: () -> Date, zone: TimeZone, previous: ReportingSnapshot? = nil
    ) throws -> ReportingSnapshot {
        try database.read { db in
            try verifyOwnership(db)
            let records = try Records(db)
            let cutoff = now()
            var prior = ReportProjection.Coverage()
            if let previous {
                guard previous.history == records.history else { throw DuskError.wrongHistory }
                guard previous.revision <= records.revision, previous.report.cutoff <= cutoff
                else { throw DuskError.stale }
                prior.projects = previous.report.projects
                prior.tasks = Set(previous.report.rows.map(\.id))
            }
            let view = try Inspection(records, id: nil, time: Int64(cutoff.timeIntervalSince1970))
            var scope = ReportProjection.Coverage(projects: Set(records.projects.map(\.id)))
            var observations: [ReportProjection.TaskID: ReportProjection.Facts] = [:]
            var identities: [UUID: ReportProjection.TaskID] = [:]
            for review in view.reviews {
                let task = review.task
                let id = ReportProjection.TaskID(project: task.effectiveSettings.id, task: task.id)
                guard scope.tasks.insert(id).inserted, review.selection.project == id.project,
                      task.target == review.selection.target else { throw DuskError.incompatible }
                identities[task.selection] = id
                observations[id] = .init(next: review.obligations.first {
                    $0.disposition == .required
                }?.nextCheck)
            }
            let aliases = try Row.fetchCursor(db, sql: "SELECT project, object, selection FROM aliases")
            while let row = try aliases.next() {
                guard let selection = UUID(uuidString: try row.decode(String.self, forColumn: "selection"))
                else { throw DuskError.incompatible }
                guard let id = identities[selection] else { continue }
                guard try row.decode(String.self, forColumn: "project") == id.project
                else { throw DuskError.incompatible }
                observations[id]?.aliases.insert(try row.decode(String.self, forColumn: "object"))
            }

            let receipts = try Row.fetchCursor(db, sql: """
                SELECT e.revision, r.request, e.body FROM evidence e
                JOIN receipts r ON r.revision = e.revision WHERE e.revision <= ? ORDER BY e.revision
                """, arguments: [records.revision])
            var evidence: [ReportingSnapshot.Reference] = []
            while let row = try receipts.next() {
                guard let request = UUID(uuidString: try row.decode(String.self, forColumn: "request"))
                else { throw DuskError.incompatible }
                let item = try JSONDecoder().decode(Evidence.self, from: row.decode(Data.self, forColumn: "body"))
                evidence.append(.init(
                    revision: try row.decode(Int.self, forColumn: "revision"), request: request,
                    observedAt: item.observedAt, sourceRevision: item.sourceRevision, task: item.task,
                    selection: item.selection, rechecked: item.rechecked, gap: item.gap))
            }
            return ReportingSnapshot(
                history: records.history, revision: records.revision, dispatchPaused: records.paused,
                reviews: view.reviews, pending: view.pending, evidence: evidence,
                report: ReportProjection(
                    cutoff: cutoff, zone: zone, admitted: scope, prior: prior, observations: observations))
        }
    }
}
