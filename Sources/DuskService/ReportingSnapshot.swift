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
    let coverage: ReportProjection.Coverage
    let report: ReportProjection
}

/// The relational keys identify the admissions independently of the decoded reviews.
struct AdmissionInventory {
    let coverage: ReportProjection.Coverage
    private let tasksBySelection: [UUID: ReportProjection.TaskID]
    fileprivate let selectionByTask: [UUID: UUID]

    init(_ db: Database, records: Records) throws {
        // Match the order in Records.init so swapping two complete bodies fails
        // even when the same set of keys appears on both sides.
        func paired<Body>(_ bodies: [Body], _ sql: String) throws -> Zip2Sequence<[Row], [Body]> {
            let rows = try Row.fetchAll(db, sql: sql)
            guard rows.count == bodies.count else { throw DuskError.incompatible }
            return zip(rows, bodies)
        }

        func uuid(_ row: Row, _ column: String) throws -> UUID {
            let text = try row.decode(String.self, forColumn: column)
            guard let value = UUID(uuidString: text), value.uuidString == text else { throw DuskError.incompatible }
            return value
        }

        var repositories: [String: Int64] = [:]
        for (row, body) in try paired(records.projects, "SELECT id, repository FROM projects ORDER BY id") {
            let id = try row.decode(String.self, forColumn: "id")
            let repository = try row.decode(Int64.self, forColumn: "repository")
            guard id.utf8.elementsEqual(body.id.utf8), repository == body.repository.id, repositories[id] == nil
            else { throw DuskError.incompatible }
            repositories[id] = repository
        }

        var selections: [UUID: (project: String, aliases: Set<String>)] = [:]
        let keys = try paired(records.selections, "SELECT id, project, object FROM selections ORDER BY rowid")
        for (row, body) in keys {
            let id = try uuid(row, "id")
            let project = try row.decode(String.self, forColumn: "project")
            let object = try row.decode(String.self, forColumn: "object")
            guard id == body.id, project.utf8.elementsEqual(body.project.utf8),
                  object.utf8.elementsEqual(body.target.pullID.utf8),
                  repositories[project] == body.target.repository, selections[id] == nil
            else { throw DuskError.incompatible }
            selections[id] = (project, Set(body.target.aliases))
        }

        // Pending selections also own aliases. Match each stored object once
        // and reject a missing alias before attaching any of them to tasks.
        let aliases = try Row.fetchCursor(db, sql: "SELECT project, object, selection FROM aliases")
        while let row = try aliases.next() {
            let id = try uuid(row, "selection")
            let project = try row.decode(String.self, forColumn: "project")
            let object = try row.decode(String.self, forColumn: "object")
            guard let owner = selections[id]?.project, owner.utf8.elementsEqual(project.utf8),
                  let alias = selections[id]?.aliases.remove(object), alias.utf8.elementsEqual(object.utf8)
            else { throw DuskError.incompatible }
        }
        guard selections.values.allSatisfy({ $0.aliases.isEmpty }) else { throw DuskError.incompatible }

        var tasks: [UUID: ReportProjection.TaskID] = [:]
        var origins: [UUID: UUID] = [:]
        for (row, body) in try paired(records.tasks, "SELECT id, selection FROM tasks ORDER BY rowid") {
            let id = try uuid(row, "id")
            let selection = try uuid(row, "selection")
            guard id == body.id, selection == body.selection, let project = selections[selection]?.project,
                  origins[id] == nil, tasks[selection] == nil else { throw DuskError.incompatible }
            origins[id] = selection
            tasks[selection] = .init(project: project, task: id)
        }
        let obligations = try paired(records.obligations, "SELECT task, kind FROM obligations ORDER BY task, kind")
        for (row, body) in obligations {
            guard try uuid(row, "task") == body.task, origins[body.task] != nil,
                  try row.decode(String.self, forColumn: "kind") == body.kind.rawValue
            else { throw DuskError.incompatible }
        }
        for (row, grant) in try paired(records.grants, "SELECT id, project FROM grants ORDER BY rowid") {
            guard try uuid(row, "id") == grant.id,
                  try row.decode(String.self, forColumn: "project").utf8.elementsEqual(grant.project.utf8)
            else { throw DuskError.incompatible }
        }
        for (row, use) in try paired(records.uses, "SELECT permission, operation FROM grantUses ORDER BY rowid") {
            guard try uuid(row, "permission") == use.grant, try uuid(row, "operation") == use.operation
            else { throw DuskError.incompatible }
        }
        selectionByTask = origins
        tasksBySelection = tasks
        coverage = .init(projects: Set(repositories.keys), tasks: Set(tasks.values))
    }

    /// Check every current admission before earlier coverage can fill a missing row.
    func observations(for reviews: [Inspection.Review]) throws -> [ReportProjection.TaskID: ReportProjection.Facts] {
        var observations: [ReportProjection.TaskID: ReportProjection.Facts] = [:]
        for review in reviews {
            let task = review.task
            let id = ReportProjection.TaskID(project: task.effectiveSettings.id, task: task.id)
            guard tasksBySelection[task.selection] == id, observations[id] == nil,
                  review.selection.id == task.selection, review.selection.project == id.project,
                  task.target == review.selection.target, task.effectiveSettings.repository.id == task.target.repository,
                  review.selection.observation.target == task.target,
                  review.selection.observation.issue?.id == task.target.issueID
            else { throw DuskError.incompatible }
            let required = review.obligations.filter { $0.disposition == .required }
            let reassess = required.contains { $0.kind == .reassessment }
            guard review.obligations.allSatisfy({ $0.scope == task.target && $0.task == task.id }),
                  required.contains(where: { $0.kind == .review }),
                  reassess == task.needsAssessment(review.selection)
            else { throw DuskError.incompatible }
            var facts = ReportProjection.Facts(aliases: Set(review.selection.target.aliases),
                                               next: required.map(\.nextCheck).joined(separator: " "))
            if reassess {
                facts.events["Reassess the linked issue"] = []
            }
            observations[id] = facts
        }
        guard Set(observations.keys) == coverage.tasks else { throw DuskError.incompatible }
        return observations
    }
}

extension ReportProjection.Coverage {
    /// Every expected identity must occur exactly once, including projects with no tasks.
    func validate(projects actualProjects: some Collection<String>,
                  tasks actualTasks: some Collection<ReportProjection.TaskID>) throws {
        guard actualProjects.count == projects.count, Set(actualProjects) == projects,
              actualTasks.count == tasks.count, Set(actualTasks) == tasks else { throw DuskError.incompatible }
    }
}

private extension Selection {
    // Two PRs can share a head. An issue edit can change the digest while
    // the linked issue keeps its identity and number.
    func matchesTarget(_ read: ReviewObservation) -> Bool {
        read.target == target && read.issue?.id == target.issueID && read.issue?.number == observation.issue?.number
    }
}

/// A refused request can still update a selection. Keep the decision and
/// its evidence together until the correct review has consumed the result.
private struct SelectionReceipt {
    let reference: ReportingSnapshot.Reference
    let change: Change
    let reply: Reply
    let item: Evidence
    let uncertainPeers: Set<UUID>
}

private extension Evidence {
    /// A zero bit rules out membership. Older and uncompared reads can
    /// omit the mask even when the observer saw a blocker.
    func listed(at position: Int, check: Int) -> Bool? {
        guard let masks = nativeBlockers, masks.indices.contains(position), let mask = masks[position]
        else { return nil }
        return mask & (1 << check) != 0
    }
}

/// Discovery can reach one selection more than once. A failed position
/// can impose a hold without undoing a change at an earlier position.
private struct PeerVisits {
    let count: Int
    // Positions in the receipt preserve the candidate's terms and listing mask.
    let compatible: [Int]
    let conflicts: [Int]
    let interrupted: Bool
    let mayReduce: Bool
}

/// A receipt can change several fields in one update. Count only changes
/// the observations establish, starting with the charged admission.
private struct SelectionRevisions {
    var minimum: Int
    var maximum: Int
    var checks: [Check]
    var digest: String?
    // Extra advances fixed by the submitted revisions above the running minimum.
    var reserved = 0
    var lastConfirmed: ReviewObservation?
    var omitted = false
    var listed = Set<String>()
    var listedChecks: [String: Check] = [:]
    var possiblePending = Set<String>()
    var retainedPending: [String: Check] = [:]
    // Some pending observations would require an update before a separate hold.
    var pendingNeedsUpdate = Set<String>()
    var pins: [String: Check.Delivery] = [:]
    var issues: [String: String] = [:]
    // A peer can add a retained blocker while its revision remains uncertain.
    var relatedUpdates = 0
    // Compare this admission read only with an overlapping interrupted read.
    var admissionAssessmentOrder: UInt64?

    /// A failed proposal is checked against the selection at discovery and
    /// again when its receipt is applied. Later visits cannot change either point.
    struct SourceCheckpoint {
        let source: Int
        let minimum: Int
        let relatedUpdates: Int
        // A later proof cannot supply terms to an earlier observation.
        let pins: [String: Check.Delivery]
    }
    var checkpoints: [SourceCheckpoint] = []

    func checkpoint(at source: Int) -> SourceCheckpoint? {
        checkpoints.last { $0.source <= source }
    }

    init(revision: Int, prerequisites: [Check], digest: String?, confirmed: ReviewObservation?,
         admissionAssessmentOrder: UInt64?) {
        minimum = revision
        maximum = revision
        checks = prerequisites
        self.digest = digest
        lastConfirmed = confirmed
        self.admissionAssessmentOrder = admissionAssessmentOrder
        for check in prerequisites where check.outcome == .mergedDelivery {
            if let issue = check.issueID { issues[check.requirement] = issue }
            if let delivery = check.delivery { pins[check.requirement] = delivery }
        }
    }

    /// Compare facts retained after a failed lookup. A shorter repeat can
    /// omit detail without undoing an identity the first lookup established.
    struct FailedRead: Equatable {
        let reason: DuskError
        let digest: String?
        let checks: [Check]
        let listedChecks: [String: Check]
        let possiblePending: Set<String>
        let retainedPending: [String: Check]
        let pendingNeedsUpdate: Set<String>
        let issues: [String: String]
        let pins: [String: Check.Delivery]
    }

    var lastFailed: FailedRead?

    /// Discovery checks the request against the state it read. Another
    /// refresh can verify or reopen the same delivery before commit.
    struct Amendment {
        let source: Int
        let revisions: ClosedRange<Int>
        let pending: Set<String>
        let pendingNeedsUpdate: Set<String>
        let pins: [String: Check.Delivery]
        var submitted: Int?

        func permits(_ key: String, delivery: String, head: String, revision: Int,
                     retained: Set<String>) -> Bool {
            guard pending.contains(key),
                  retained.contains(key),
                  !pendingNeedsUpdate.contains(key) || revision > revisions.lowerBound else { return false }
            guard let pin = pins[key] else { return true }
            return pin.item == delivery && (pin.head == nil || pin.head == head)
        }
    }

    var amendments: [Amendment] = []

    mutating func recordEligibility(at source: Int) {
        checkpoints.append(SourceCheckpoint(source: source, minimum: minimum,
                                            relatedUpdates: relatedUpdates, pins: pins))
        var pending = possiblePending.union(listed)
        for check in checks where check.outcome == .mergedDelivery && !check.verified {
            pending.insert(check.requirement)
        }
        // Keep the admission and each transition into or out of eligibility.
        if pending.isEmpty && amendments.last?.pending.isEmpty == true { return }
        amendments.append(Amendment(source: source, revisions: minimum...maximum, pending: pending,
                                    pendingNeedsUpdate: pendingNeedsUpdate, pins: pins))
    }

    // A late refusal describes the revision at discovery. Keep the bounds
    // cumulative so a later change cannot pay for an earlier request.
    mutating func basis(at source: Int, revision: Int) throws -> Amendment? {
        guard let index = amendments.lastIndex(where: { $0.source <= source }) else { return nil }
        let basis = amendments[index]
        guard basis.revisions.contains(revision), basis.submitted == nil || basis.submitted == revision
        else { throw DuskError.incompatible }
        amendments[index].submitted = revision
        reserved = max(reserved, revision - basis.revisions.lowerBound)
        return basis
    }

    /// Compare exact revisions in discovery order, even if the requests
    /// committed out of order. Each interval must account for its own edits.
    func validateRevision(_ final: Int) throws {
        var previous = 0
        var bounds = 0...0
        func check(_ value: Int, within range: ClosedRange<Int>) throws {
            guard value >= previous, value - previous >= range.lowerBound - bounds.lowerBound,
                  value - previous <= range.upperBound - bounds.upperBound else { throw DuskError.incompatible }
            previous = value
            bounds = range
        }
        for basis in amendments {
            if let revision = basis.submitted { try check(revision, within: basis.revisions) }
        }
        if previous > 0 { try check(final, within: minimum...maximum) }
        if omitted && final > maximum { throw DuskError.incompatible }
    }

    mutating func allowUpdates(_ count: Int) throws {
        guard maximum <= Int.max - count else { throw DuskError.incompatible }
        maximum += count
    }

    mutating func accept(_ read: ReviewObservation) throws {
        for check in read.prerequisites where check.outcome == .mergedDelivery {
            let key = check.requirement
            if let issue = check.issueID {
                guard issues[key] == nil || issues[key] == issue else { throw DuskError.incompatible }
                issues[key] = issue
            }
            guard let delivery = check.delivery else { continue }
            if let pin = pins[key] {
                guard pin.item == delivery.item, !pin.conflicts(with: delivery) else { throw DuskError.incompatible }
                if pin.head != nil { continue }
            }
            pins[key] = delivery
        }
        // Compare the checks the writer retains after binding known identities.
        // A later pending read can omit an ID or delivery without removing it.
        checks = read.prerequisites.map { read in
            var installed = read
            if !installed.verified, let old = checks.first(where: { $0.requirement == read.requirement })
                ?? listedChecks[read.requirement] ?? retainedPending[read.requirement] {
                if installed.issueID == nil { installed.issueID = old.issueID }
                if installed.delivery == nil || old.delivery?.head != nil { installed.delivery = old.delivery }
            }
            return installed
        }
        listed.removeAll()
        listedChecks.removeAll()
        possiblePending.removeAll()
        retainedPending.removeAll()
        pendingNeedsUpdate.removeAll()
    }

    /// A peer listing can establish a pending check before that check appears
    /// in a completed read of the selected PR.
    func pendingCheck(_ key: String, for choice: Selection) -> Check? {
        if let check = checks.first(where: { $0.requirement == key }) {
            return check.verified ? nil : check
        }
        if let check = listedChecks[key] ?? retainedPending[key] { return check }
        guard possiblePending.contains(key), let issue = issues[key] else { return nil }
        return .pendingDelivery(key, issueID: issue, reason: "Listed blocker needs delivery evidence.")
    }

    /// Keep an identified delivery object without treating its head as proof.
    /// Every source of a pending check updates the same identity and pin.
    mutating func bindPending(_ key: String, issue: String, delivery: Check.Delivery,
                              for choice: Selection) -> Bool {
        guard var check = pendingCheck(key, for: choice),
              issues[key] == nil || issues[key] == issue,
              check.issueID == nil || check.issueID == issue else { return false }
        let nomination = Check.Delivery(item: delivery.item, id: delivery.id, head: nil)
        if let pin = pins[key] ?? check.delivery {
            guard pin.item == nomination.item, !pin.conflicts(with: nomination) else { return false }
        }
        var changed = false
        if issues[key] == nil { issues[key] = issue; changed = true }
        if pins[key] == nil { pins[key] = nomination; changed = true }
        if check.issueID == nil { check.issueID = issue; changed = true }
        if check.delivery == nil { check.delivery = nomination; changed = true }
        if let index = checks.firstIndex(where: { $0.requirement == key }) {
            checks[index] = check
        } else if listedChecks[key] != nil {
            listedChecks[key] = check
        } else {
            retainedPending[key] = check
        }
        return changed
    }

    /// A completed read can name a pending delivery without verifying it.
    /// Keep that identity when the attempted amendment supplied its terms.
    mutating func retainNomination(_ read: ReviewObservation, choice: Selection,
                                   supplied: [Requirement]) -> Bool {
        var changed = false
        let pending = Set(checks.filter { !$0.verified }.map(\.requirement))
            .union(listedChecks.values.filter { !$0.verified }.map(\.requirement))
            .union(retainedPending.keys).union(possiblePending)
        for key in pending {
            guard let observed = read.prerequisites.first(where: { $0.requirement == key }),
                  let issue = observed.issueID, let delivery = observed.delivery,
                  (choice.candidate.requirements + supplied).contains(where: { term in
                      guard let item = term.delivery else { return false }
                      return (try? GitHubItem(term.issue).key) == key
                          && (try? GitHubItem(item).key) == delivery.item
                  })
            else { continue }
            if bindPending(key, issue: issue, delivery: delivery, for: choice) { changed = true }
        }
        return changed
    }

    /// Once installed, a blocker must survive each successful check.
    /// A pending result can omit details while its original pin remains.
    func respectsPins(_ read: ReviewObservation) -> Bool {
        guard read.prerequisites.count <= Requirement.limit else { return false }
        var byKey: [String: Check] = [:]
        var deliveries: [Check.Delivery] = []
        for check in read.prerequisites {
            guard byKey.updateValue(check, forKey: check.requirement) == nil else { return false }
            if let delivery = check.delivery {
                guard !deliveries.contains(where: delivery.conflicts) else { return false }
                deliveries.append(delivery)
            }
        }
        func retained(_ key: String, _ old: Check?) -> Bool {
            guard let check = byKey[key] else { return false }
            if let issue = issues[key] ?? old?.issueID, check.issueID != issue,
               check.verified || check.issueID != nil { return false }
            guard let pin = pins[key] ?? old?.delivery else { return true }
            if let observed = check.delivery, pin.item != observed.item || pin.conflicts(with: observed) { return false }
            if pin.head != nil && deliveries.contains(where: pin.conflicts) { return false }
            if check.verified, let head = pin.head {
                guard check.delivery?.head == head, check.outcome == old?.outcome else { return false }
                if let merge = pin.merge ?? check.delivery?.merge, check.outcome == .mergedDelivery {
                    return check.evidence == Check.Delivery.evidence(item: pin.item, head: head, merge: merge)
                }
            }
            return true
        }
        return checks.allSatisfy { retained($0.requirement, $0) } && listed.allSatisfy { retained($0, nil) }
    }

    /// The writer compares the live head and merge before saving a pending
    /// result. A different issue on the same PR can dispute that result.
    /// A missing backlink produces the same pending nomination.
    func sharedDelivery(in read: ReviewObservation) -> Bool {
        read.prerequisites.contains { pending in
            guard !pending.verified, let delivery = pending.delivery else { return false }
            return read.prerequisites.contains { peer in
                guard peer.requirement != pending.requirement else { return false }
                let prior = pins[peer.requirement] ?? checks.first { $0.requirement == peer.requirement }?.delivery
                guard let proof = peer.delivery?.head == nil ? prior : peer.delivery else { return false }
                return proof.head != nil && proof.item == delivery.item && proof.id == delivery.id
            }
        }
    }

    /// A native listing belongs to the linked issue. Another PR's terms
    /// and delivery cannot supply proof for this selection.
    mutating func relatedBlockers(_ item: Evidence, for choice: Selection, reduced: Bool,
                                  resumeOrder: [Selection]) -> (definite: Bool, possible: Bool) {
        guard let issue = choice.observation.issue, choice.target.issueID == issue.id
        else { return (false, false) }
        var added = false
        var possible = false
        func include(_ key: String, _ id: String, explicit: Bool) {
            // Possible retained keys use capacity even before a completed read.
            let tracked = Set(checks.map(\.requirement)).union(listed)
                .union(possiblePending).union(retainedPending.keys)
            guard !listed.contains(key), !checks.contains(where: { $0.requirement == key }),
                  issues[key] == nil || issues[key] == id,
                  tracked.count < Requirement.limit else { return }
            let retained = choice.observation.prerequisites.contains {
                $0.requirement == key && $0.issueID == id && $0.outcome == .mergedDelivery
            }
            // Reduction can discard a proposal's pending checks. A surviving
            // listing binds membership, even before a delivery is nominated.
            guard (explicit && !reduced) || retained else { return }
            if explicit {
                if !possiblePending.contains(key) { added = true }
                listed.insert(key)
                listedChecks[key] = .pendingDelivery(key, issueID: id,
                                                      reason: "Listed blocker needs delivery evidence.")
                issues[key] = id
            } else {
                if !possiblePending.contains(key) { possible = true }
                possiblePending.insert(key)
                if issues[key] == nil { issues[key] = id }
            }
        }
        var included = Set<Int>()
        func includeRead(at position: Int) {
            guard included.insert(position).inserted else { return }
            let read = item.observations[position]
            guard read.target.repository == choice.target.repository, read.target.issueID == issue.id,
                  read.issue?.id == issue.id, read.issue?.number == issue.number else { return }
            for (index, check) in read.prerequisites.enumerated().sorted(by: {
                $0.element.requirement < $1.element.requirement
            }) {
                guard let id = check.issueID else { continue }
                // A delivery detail alone cannot establish membership.
                let mask = item.listed(at: position, check: index)
                guard mask != false else { continue }
                include(check.requirement, id, explicit: mask == true)
            }
        }
        // The writer applies the selection's own visit before shared issue reads.
        // A changed base can still leave the native listing in place.
        let positionsByPull = Dictionary(grouping: item.observations.indices) { item.observations[$0].target.pullID }
        func includeOwnReads(for selection: Selection) {
            for position in positionsByPull[selection.target.pullID] ?? [] {
                let target = item.observations[position].target
                if target.repository == selection.target.repository && target.number == selection.target.number {
                    includeRead(at: position)
                }
            }
        }
        var partials = (item.interruptedIssues ?? [:]).filter { $0.value.sameIssue(as: choice) }
        func includePartial(for id: UUID) {
            guard let progress = partials.removeValue(forKey: id) else { return }
            for (key, issue) in progress.blockers.sorted(by: { $0.key < $1.key }) {
                include(key, issue, explicit: true)
            }
        }
        // Resume records this selection's visit before related issue reads,
        // even when another selection appears first in the resume input.
        if !resumeOrder.isEmpty {
            includeOwnReads(for: choice)
            includePartial(for: choice.id)
            for peer in resumeOrder where peer.id != choice.id {
                includeOwnReads(for: peer)
                includePartial(for: peer.id)
            }
        }
        // A delegated search reaches completed candidates before the failed
        // candidate that supplied its final partial listing.
        for position in item.observations.indices { includeRead(at: position) }
        for id in partials.keys.sorted(by: {
            let left = partials[$0]?.issueReadOrder
            let right = partials[$1]?.issueReadOrder
            if left == right { return $0.uuidString < $1.uuidString }
            return (left ?? .max) < (right ?? .max)
        }) { includePartial(for: id) }
        return (added, possible)
    }

    /// The writer keeps established identities when a pending read omits them.
    func samePendingCheck(_ old: Check, _ read: Check) -> Bool {
        var sample = read
        if sample.issueID == nil { sample.issueID = old.issueID }
        if sample.delivery == nil || old.delivery?.head != nil { sample.delivery = old.delivery }
        return sample == old
    }

    func changesCheck(_ read: Check) -> Bool {
        let key = read.requirement
        if let old = checks.first(where: { $0.requirement == key }) {
            return read.verified != old.verified || (!read.verified && !samePendingCheck(old, read))
        }
        if read.verified { return true }
        if let old = listedChecks[key] ?? retainedPending[key] { return !samePendingCheck(old, read) }
        if listed.contains(key) { return false }
        return !possiblePending.contains(key)
    }

    /// Replacing a verified sample's read time leaves the original proof
    /// in place. A changed pending result can still advance the selection.
    func repeats(_ read: ReviewObservation) -> Bool {
        guard let prior = lastConfirmed, prior.created == read.created, prior.issue == read.issue,
              prior.prerequisites.count == read.prerequisites.count else { return false }
        return zip(prior.prerequisites, read.prerequisites).allSatisfy { old, new in
            var sample = new
            if old.verified && new.verified { sample.proofReadOrder = old.proofReadOrder }
            return old == sample
        }
    }

    mutating func observe(_ item: Evidence, change: Change, choice: Selection, committed: Bool,
                          priorHold: DuskError?, reduced: Bool, visits: PeerVisits?,
                          resumeOrder: [Selection]) throws {
        let id = choice.id
        let direct = item.selection == id
        let reason = direct ? item.gap : item.holds[id.uuidString]
        let proof = item.confirmations?[id]
        let complete = (direct && reason == nil) || proof?.fetchStarted != nil
        let reads = item.observations
        let confirmed = complete ? (visits?.compatible.last.map { reads[$0] }
            ?? reads.last(where: choice.matchesTarget)) : nil
        var changed = (complete || reason != nil) && reason != priorHold
        if direct, reason == nil, case .refresh(let request) = change, request.requirements != nil {
            changed = true
        }

        // One visit can change the target, blockers and digest together.
        // A delegated choice can visit the same target through two aliases.
        let positions = visits?.count ?? 1
        var advances = Set<Int>()
        if let samples = proof?.samples?.filter({ $0.supersededAt == nil }), let last = samples.last,
           last.order == proof?.fingerprint, zip(samples, samples.dropFirst()).allSatisfy({ $0.order <= $1.order }) {
            if let digest, samples.contains(where: { $0.digest != digest }) { changed = true }
            // Count separate changes only when the samples and visits agree.
            // A listing and its detail can also show an edit and a reversion.
            if let visits, !visits.mayReduce, visits.compatible.count > 1,
               samples.map(\.digest) == visits.compatible.compactMap({ reads[$0].issue?.digest }) {
                var prior = digest
                for (position, sample) in zip(visits.compatible, samples) {
                    if let prior, sample.digest != prior { advances.insert(position) }
                    prior = sample.digest
                }
            }
            digest = last.digest
        } else if let current = confirmed?.issue?.digest {
            if let digest, current != digest { changed = true }
            digest = current
        }

        // Match changes by position, even when two samples share a clock
        // reading. A different proof read time alone changes no requirement.
        var installed = false
        var disputedPending = Set<Int>()
        var installedAt: [String: Int] = [:]
        if let visits, !visits.mayReduce, let first = visits.compatible.first,
           visits.compatible.count + visits.conflicts.count + (visits.interrupted ? 1 : 0) == positions,
           proof?.samples?.contains(where: { $0.supersededAt != nil }) != true {
            // A changed target leaves the preceding update in place. An
            // unexplained failure on a matching target proves no installation.
            let inherited = priorHold != nil && reason == priorHold
                && (choice.reverseIssueNumber != nil || priorHold == .prerequisiteLimit)
            let conflict = reason == .identity ? visits.conflicts.first : nil
            let installs = complete || inherited || visits.interrupted || conflict != nil
                || (reason == .observation && visits.compatible.count > 1)
            var firstInstalled = false
            for position in visits.compatible {
                let read = reads[position]
                guard respectsPins(read) else {
                    if complete { throw DuskError.incompatible }
                    continue
                }
                // A disputed pending read may or may not have been installed.
                // Later stored status cannot settle which visit changed it.
                if !complete && (reason == .identity || visits.interrupted || reason == .prerequisiteLimit)
                    && sharedDelivery(in: read) {
                    disputedPending.insert(position)
                    continue
                }
                guard installs else { continue }
                if read.prerequisites.contains(where: changesCheck) { advances.insert(position) }
                try accept(read)
                installed = true
                for check in read.prerequisites { installedAt[check.requirement] = position }
                if position == first { firstInstalled = true }
            }
            // A hold can clear on the first visit and recur at a later one.
            let canClear = firstInstalled && priorHold != .prerequisiteLimit && choice.reverseIssueNumber == nil
                && first < (visits.conflicts.first ?? reads.count)
            if positions > 1 && canClear && priorHold != nil { advances.insert(first) }
            if let conflict, priorHold != reason || canClear { advances.insert(conflict) }
            if visits.interrupted, reason != nil, priorHold == nil || canClear,
               advances.allSatisfy({ $0 == first }) {
                advances.insert(reads.count)
            }
        }

        // The capacity hold blocks confirmation, but a proved amendment can
        // still replace a pending check in the retained selection.
        if !installed, direct, reason == .prerequisiteLimit, priorHold == reason,
           case .refresh(let request) = change,
           let read = reads.first, choice.matchesTarget(read), respectsPins(read) {
            let supplied = request.requirements ?? []
            let proved = !supplied.isEmpty && supplied.allSatisfy { term in
               guard let key = try? GitHubItem(term.issue).key,
                     let check = read.prerequisites.first(where: { $0.requirement == key }),
                     check.verified, let delivery = check.delivery, let item = term.delivery,
                     let head = term.head, let normalized = try? GitHubItem(item).key
               else { return false }
               return delivery.item == normalized && delivery.head == head
            }
            let reopening = supplied.isEmpty && read.prerequisites.contains { check in
                !check.verified && checks.contains(where: {
                    $0.requirement == check.requirement && $0.verified
                }) && pins[check.requirement]?.head != nil
            }
            if proved || reopening {
                try accept(read)
                installed = true
            }
        }
        if !installed, let read = confirmed {
            if read.prerequisites.contains(where: changesCheck) { changed = true }
            try accept(read)
        }
        // Related issue reads can follow a successful visit in the same receipt.
        let related = relatedBlockers(item, for: choice, reduced: reduced, resumeOrder: resumeOrder)
        if related.definite || related.possible {
            if related.definite { changed = true }
            relatedUpdates += 1
        }
        let applicable = reads.filter(choice.matchesTarget)
        if reduced {
            for check in applicable.flatMap(\.prerequisites)
                where !check.verified && possiblePending.contains(check.requirement)
                    && issues[check.requirement] == check.issueID && retainedPending[check.requirement] == nil {
                retainedPending[check.requirement] = check
            }
        }
        if !complete, case .refresh(let request) = change, request.selection == id,
           let supplied = request.requirements, let read = reads.first,
           read.target.repository == choice.target.repository,
           read.target.pullID == choice.target.pullID, read.target.number == choice.target.number,
           retainNomination(read, choice: choice, supplied: supplied) {
            changed = true
        }
        if !complete {
            if let progress = item.interruptedIssues?[id], progress.samePull(as: choice),
               direct || reduced {
                // A detail can bind an existing blocker. Only the listing
                // can add one, and a conflict keeps the earlier identity.
                let supplied: [Requirement]
                if case .refresh(let request) = change, request.selection == id {
                    supplied = request.requirements ?? []
                } else {
                    supplied = []
                }
                for (key, detail) in progress.dependencies {
                    if let delivery = detail.delivery,
                       (choice.candidate.requirements + supplied).contains(where: { term in
                           guard let item = term.delivery else { return false }
                           return (try? GitHubItem(term.issue).key) == key
                               && (try? GitHubItem(item).key) == delivery.item
                       }), bindPending(key, issue: detail.issueID, delivery: delivery, for: choice) {
                        changed = true
                    } else if pins[key] == nil, issues[key] == detail.issueID
                                || (issues[key] == nil && checks.contains { $0.requirement == key }) {
                        if issues[key] == nil { issues[key] = detail.issueID; changed = true }
                    }
                }
            }
            // An uncertain visit can reopen an existing check. New keys
            // need a listing on the linked issue, checked above.
            if !installed || !disputedPending.isEmpty {
                let possible = installed ? disputedPending.sorted() : visits?.compatible ?? reads.indices.filter {
                    !direct && reason == nil && committed && choice.matchesTarget(reads[$0])
                }
                for position in possible where respectsPins(reads[position]) {
                    for check in reads[position].prerequisites where check.outcome == .mergedDelivery && !check.verified {
                        let key = check.requirement
                        if let later = installedAt[key], position <= later { continue }
                        if let old = checks.first(where: { $0.requirement == key }) {
                            // A later identity hold cannot pay for installing an earlier regression.
                            if old.verified, disputedPending.contains(position), !possiblePending.contains(key) {
                                pendingNeedsUpdate.insert(key)
                            } else if !disputedPending.contains(position), advances.contains(position)
                                        || (positions == 1 && changed) {
                                pendingNeedsUpdate.remove(key)
                            }
                            possiblePending.insert(key)
                        }
                    }
                }
            }
        }
        // A reduced refusal names only the selections it actually changed.
        // A peer's independent read does not turn this selection's repeat into an update.
        let required = reduced ? 1 : max(advances.count, changed ? 1 : 0)
        let single = positions == 1 && applicable.count == 1 && listed.isEmpty && !related.possible
            && item.interruptedIssues?.values.contains(where: { $0.sameIssue(as: choice) }) != true
        // An omitted visit can leave a recovery between two recorded failures.
        let noTargetRead = !reads.contains(where: choice.matchesTarget)
        let failedRead: FailedRead? = if let reason, noTargetRead,
                                         direct || item.rechecked.contains(id) {
            FailedRead(reason: reason, digest: digest, checks: checks, listedChecks: listedChecks,
                       possiblePending: possiblePending, retainedPending: retainedPending,
                       pendingNeedsUpdate: pendingNeedsUpdate, issues: issues, pins: pins)
        } else {
            nil
        }
        let repeatedFacts = failedRead != nil && failedRead == lastFailed
        let repeatedFailure = !omitted && reason != nil && reason == priorHold && noTargetRead
            && repeatedFacts
        let unchanged = required == 0 && (repeatedFailure || (single && confirmed.map(repeats) == true))
        try allowUpdates(unchanged ? 0 : positions)
        minimum += required
        lastConfirmed = single ? confirmed : nil
        lastFailed = failedRead
    }
}

/// Reconstruct only the preconditions needed to check the original admission.
/// A launch has no observation. A refusal may have one, but spends no permission.
private struct ReceiptSequence {
    let portfolio: PortfolioReference
    let records: Records
    let selections: [UUID: Selection]
    let initialization: String
    var revision = 0
    var settings = 0
    var authority = 0
    var paused = false
    var revoked: [UUID: Int] = [:]
    var admissionGrants: [UUID: UUID] = [:]
    var admissions: [UUID: (id: ReportProjection.TaskID, grant: UUID, revision: Int,
                            prerequisites: [Check], admittedAt: Int)] = [:]
    var projects: [ProjectSettings] = []
    var selected: [UUID: Int] = [:]
    var priorHolds: [UUID: DuskError] = [:]
    var revisions: [UUID: SelectionRevisions] = [:]
    var dependencies: [UUID: [String: Int]] = [:]
    var selectionGrants: [UUID: Grant] = [:]
    var selectionUses: [UUID: [Int]] = [:]
    // Candidate proof terms change only after a successful pre-admission refresh.
    var selectionTerms: [UUID: [(revision: Int, terms: [Requirement])]] = [:]

    // A refusal may arrive after a concurrent write. Keep the permission
    // counters at each source revision and date changes by receipt order.
    var sources: [(expected: Preconditions, paused: Bool, projects: [ProjectSettings])] = []

    // Each selection belongs to one verified project. A revocation restricts
    // that selection from its receipt onward, even for another admission grant.
    private func restricted(_ selection: UUID) -> Bool {
        revoked.keys.contains { admissionGrants[$0] == selection }
    }

    mutating func read(_ row: Row) throws -> SelectionReceipt? {
        sources.append((Preconditions(history: portfolio.history, settings: settings, authority: authority),
                        paused, projects))
        revision += 1
        let caller = try row.decode(String.self, forColumn: "caller")
        let key = try row.decode(String.self, forColumn: "request")
        let command = try row.decode(Data.self, forColumn: "normalized")
        let result = try row.decode(Data.self, forColumn: "reply")
        guard try row.decode(Int.self, forColumn: "revision") == revision,
              let request = UUID(uuidString: key), request.uuidString == key,
              let reply = try? Wire.decode(Reply.self, from: result),
              reply.requestID == request, reply.revision == revision,
              reply.kind == .committed || reply.kind == .refused, reply.payload == nil, reply.message.isMeaningful
        else { throw DuskError.incompatible }

        guard let body = try row.decode(Data?.self, forColumn: "body") else {
            let first = revision == 1
            let launch = first ? Launch.initialize(portfolio) : Launch.paused(portfolio)
            guard caller == OwnerID.current, reply.kind == .committed, !first || key == initialization,
                  reply.reference == (first ? portfolio.history.uuidString : nil), command == (try Wire.encode(launch))
            else { throw DuskError.incompatible }
            if !first {
                paused = true
                authority += 1
            }
            return nil
        }

        guard revision > 1, let change = try? Wire.decode(Change.self, from: command),
              let instruction = try? Instruction(caller: caller, request: request, change: change),
              instruction.normalized == command,
              let item = try? JSONDecoder().decode(Evidence.self, from: body),
              item.sourceRevision > 0, item.sourceRevision < revision
        else { throw DuskError.incompatible }
        let checked = Set(item.rechecked.map(\.uuidString))
        guard checked.count == item.rechecked.count, checked.isSuperset(of: item.holds.keys),
              item.selection.map({ !checked.contains($0.uuidString) }) ?? (item.task == nil)
        else { throw DuskError.incompatible }
        // A single visit either returned a result or stopped partway.
        // Delegated lookups can reach the same target in different positions.
        if let interrupted = item.interruptedIssues, !interrupted.isEmpty {
            for (id, progress) in interrupted {
                if let choice = selections[id], selected[id, default: .max] <= item.sourceRevision,
                   progress.repository != choice.target.repository {
                    throw DuskError.incompatible
                }
            }
            switch change {
            case .resume:
                for id in interrupted.keys {
                    guard let choice = selections[id], selected[id, default: .max] <= item.sourceRevision,
                          !item.observations.contains(where: choice.matchesTarget) else { throw DuskError.incompatible }
                }
            case .select(let input) where input.grant != nil:
                guard item.gap != nil else { throw DuskError.incompatible }
            default:
                guard item.observations.isEmpty else { throw DuskError.incompatible }
            }
        }
        try checkFetches(item, change: change)
        var visits: [UUID: PeerVisits] = [:]
        let uncertain = try record(change, reply: reply, item: item, visits: &visits)
        for (id, peer) in visits where !checked.contains(id.uuidString) {
            revisions[id]?.omitted = true
            // A surviving partial confirmation can leave recovery uncertain.
            // Only compatible visits can explain an extra update.
            if uncertain.contains(id), item.confirmations?[id] != nil {
                revisions[id]?.lastConfirmed = nil
                try revisions[id]?.allowUpdates(peer.compatible.count)
                revisions[id]?.recordEligibility(at: revision)
            }
        }
        let resumeOrder: [Selection]
        if case .resume = change, reply.kind == .committed {
            resumeOrder = item.rechecked.compactMap { selections[$0] }
        } else {
            resumeOrder = []
        }
        for id in item.rechecked + [item.selection].compactMap({ $0 }) {
            guard let choice = selections[id] else { throw DuskError.incompatible }
            recordDependencies(item, for: choice)
            let prior = priorHolds[id]
            let reason = item.selection == id ? item.gap : item.holds[id.uuidString]
            if reason != nil || item.selection == id || item.confirmations?[id]?.fetchStarted != nil {
                priorHolds[id] = reason
            }
            guard let original = admissions[id] else { continue }
            if revisions[id] == nil {
                let read = item.observations.first
                revisions[id] = SelectionRevisions(revision: original.revision,
                                                   prerequisites: original.prerequisites,
                                                   digest: read?.issue?.digest, confirmed: read,
                                                   admissionAssessmentOrder: item.confirmations?[id]?.assessment)
            } else {
                let reduced = reducedRefusal(reply, change: change, item: item)
                try revisions[id]?.observe(item, change: change, choice: choice, committed: reply.kind == .committed,
                                           priorHold: prior, reduced: reduced, visits: visits[id],
                                           resumeOrder: resumeOrder)
            }
            if reply.kind == .committed, let order = item.confirmations?[id]?.assessment,
               case .recordAssessment = change {
                revisions[id]?.admissionAssessmentOrder = order
            }
            revisions[id]?.recordEligibility(at: revision)
        }
        if let selection = item.selection, admissions[selection]?.id.task != item.task { throw DuskError.incompatible }
        let reference = ReportingSnapshot.Reference(
            revision: revision, request: request, observedAt: item.observedAt,
            sourceRevision: item.sourceRevision, task: item.task, selection: item.selection,
            rechecked: item.rechecked, gap: item.gap)
        return SelectionReceipt(reference: reference, change: change, reply: reply, item: item,
                                uncertainPeers: uncertain)
    }

    private func reducedRefusal(_ reply: Reply, change: Change, item: Evidence) -> Bool {
        guard reply.kind == .refused else { return false }
        if item.sourceRevision < revision - 1 { return true }
        // A delegated grant can expire between discovery and commit without another write.
        if case .select(let input) = change, input.grant != nil {
            return reply.message == DuskError.authority.rawValue
        }
        return false
    }

    private mutating func record(_ change: Change, reply: Reply, item: Evidence,
                                 visits: inout [UUID: PeerVisits]) throws -> Set<UUID> {
        let committed = reply.kind == .committed
        let reference = reply.reference
        // Resume can change a selection's hold before a lookup leaves a keyed
        // progress record. A carried hold does not prove another lookup ran.
        let newResumeHold: Bool
        if case .resume = change {
            newResumeHold = item.rechecked.contains { id in
                guard let reason = item.holds[id.uuidString] else { return false }
                return priorHolds[id] != reason
            }
        } else {
            newResumeHold = false
        }
        // A failed lookup can retain its source even when reduction removes
        // the completed observation. Validate the request at that source.
        let reachedDiscovery = item.selection != nil || !item.observations.isEmpty || item.gap != nil
            || item.interruptedIssues?.isEmpty == false || newResumeHold
        if reachedDiscovery, let expected = change.expected {
            guard expected == sources[item.sourceRevision].expected else { throw DuskError.incompatible }
        }
        if committed, let expected = change.expected {
            guard expected.history == portfolio.history, expected.settings == settings, expected.authority == authority
            else { throw DuskError.incompatible }
        }
        guard committed || reference == nil, item.rechecked.allSatisfy(selected.keys.contains)
        else { throw DuskError.incompatible }

        // A rejected or stale request may have only peer observations. When
        // there is a direct result it must belong to the named selection or task.
        func direct(selection: UUID? = nil, task: UUID? = nil) throws {
            // Reduction can drop the direct result. A surviving interruption
            // still identifies the one selection addressed at discovery.
            if let keys = item.interruptedIssues?.keys, let id = keys.first {
                guard keys.count == 1, selected[id, default: .max] <= item.sourceRevision,
                      selection == nil || selection == id else { throw DuskError.incompatible }
                if let task {
                    guard let original = admissions[id], original.id.task == task,
                          original.admittedAt <= item.sourceRevision else { throw DuskError.incompatible }
                }
            }
            if item.selection == nil && !committed {
                if let id = selection, item.rechecked.contains(id), priorHolds[id] != nil,
                   item.interruptedIssues?[id] != nil, item.holds[id.uuidString] == nil {
                    throw DuskError.incompatible
                }
                return
            }
            guard let id = item.selection, selection == nil || selection == id,
                  task == nil || task == item.task, item.sourceRevision == revision - 1,
                  selected[id] != nil, let choice = selections[id], item.observations.count <= 1
            else { throw DuskError.incompatible }
            if let gap = item.gap {
                // Reconciliation throws this error before the command can
                // make its own decision. Peer holds have independent causes.
                guard !committed, reply.message == gap.rawValue, item.confirmations?[id]?.fetchStarted == nil
                else { throw DuskError.incompatible }
            } else {
                guard let read = item.observations.first, choice.matchesTarget(read) else { throw DuskError.incompatible }
                try checkPrerequisites(read, for: id)
                switch change {
                case .refresh: break
                default:
                    try checkVerifiedInputs(read, supplied: [], choice: choice, source: item.sourceRevision)
                }
                // A successful read can still precede a separate refusal.
                // Refresh has no further decision after reconciliation.
                if !committed {
                    guard let reason = DuskError(rawValue: reply.message) else { throw DuskError.incompatible }
                    switch change {
                    case .admit(let request):
                        // A repeat returns the existing task even if the grant
                        // has expired. Only a different grant causes a conflict.
                        if let prior = admissions[id] {
                            guard request.grant != prior.grant, reason == .conflict else { throw DuskError.incompatible }
                        } else if ![DuskError.held, .authority, .stale, .invalidInput].contains(reason) {
                            throw DuskError.incompatible
                        }
                    case .authorizeAdmission where admissions[id] != nil:
                        guard reason == .stale else { throw DuskError.incompatible }
                    case .authorizeAdmission where [DuskError.stale, .invalidInput, .authority].contains(reason),
                         .authorizeAssignment where [DuskError.stale, .held, .authority].contains(reason),
                         .recordAssessment where [DuskError.stale, .unauthorized].contains(reason): break
                    default: throw DuskError.incompatible
                    }
                }
            }
        }
        switch change {
        case .register, .authorizeSelection, .revoke, .pause:
            guard item.selection == nil, item.rechecked.isEmpty, item.observations.isEmpty,
                  item.confirmations?.isEmpty != false, item.interruptedIssues?.isEmpty != false
            else { throw DuskError.incompatible }
        case .resume:
            // A committed resume visited every selection in its input,
            // including pending work. A refused attempt can be partial.
            guard item.selection == nil,
                  !committed || (item.sourceRevision == revision - 1 && Set(item.rechecked) == Set(selected.keys))
            else { throw DuskError.incompatible }
            if committed { try checkResume(item) }
            for read in item.observations {
                for id in item.rechecked {
                    guard let choice = selections[id], choice.matchesTarget(read) else { continue }
                    try checkVerifiedInputs(read, supplied: [], choice: choice, source: item.sourceRevision)
                }
            }
        case .select(let input):
            guard item.task == nil, committed || item.selection == nil else { throw DuskError.incompatible }
            let uncertain = try checkChoice(input, reply: reply, item: item, visits: &visits)
            if !committed { return uncertain }
        case .refresh(let input):
            // A reduced refusal may retain only the failed lookup. Carried
            // issue samples alone do not prove that this request ran.
            if item.selection != nil || item.gap != nil || !item.observations.isEmpty
                || item.interruptedIssues?.isEmpty == false {
                guard selected[input.selection, default: .max] <= item.sourceRevision,
                      let choice = selections[input.selection] else { throw DuskError.incompatible }
                if let read = item.observations.first {
                    guard item.observations.count == 1,
                          let project = project(choice.project, at: item.sourceRevision),
                          matches(choice.candidate, read, in: project) else { throw DuskError.incompatible }
                }
                if input.requirements != nil {
                    try checkAmendment(input, for: choice, item: item)
                }
                if let read = item.observations.first {
                    try checkVerifiedInputs(read, supplied: input.requirements ?? [],
                                            choice: choice, source: item.sourceRevision)
                }
            }
            try direct(selection: input.selection)
        case .authorizeAdmission(let input): try direct(selection: input.scope.selection)
        case .admit(let input): try direct(selection: input.selection)
        case .authorizeAssignment(let input): try direct(task: input.scope.task)
        case .recordAssessment(let input): try direct(task: input.record.task)
        }
        guard committed else { return [] }

        switch change {
        case .register(let input):
            guard input.history == portfolio.history, input.revision == settings, reference == nil
            else { throw DuskError.incompatible }
            projects = input.settings.projects.map { project in
                var mapped = project
                mapped.account = project.account ?? input.settings.account
                return mapped
            }
            settings += 1
        case .pause, .resume:
            guard reference == nil else { throw DuskError.incompatible }
            if case .pause = change { paused = true } else { paused = false }
            authority += 1
        case .revoke(let input):
            guard item.sourceRevision == revision - 1, reference == input.grant.uuidString,
                  revoked.updateValue(revision, forKey: input.grant) == nil,
                  let grant = records.grants.first(where: { $0.id == input.grant }),
                  grant.revokedAt == item.observedAt else { throw DuskError.incompatible }
            switch grant.scope {
            case .admission(let scope):
                guard admissionGrants[grant.id] == scope.selection else { throw DuskError.incompatible }
            case .selection:
                guard selectionGrants[grant.id] != nil else { throw DuskError.incompatible }
            case .assignment: break
            }
            authority += 1
        case .select:
            if let id = item.selection {
                selected[id] = revision
                if let grant = selections[id]?.grant {
                    selectionUses[grant, default: []].append(revision)
                    authority += 1
                }
            }
        case .authorizeSelection, .authorizeAdmission:
            guard let grant = records.grants.first(where: { $0.id.uuidString == reference }),
                  grant.expected == change.expected, grant.issuer == records.owner, grant.issuedAt == item.observedAt,
                  grant.validUntil > grant.issuedAt else { throw DuskError.incompatible }
            if case .authorizeSelection(let permission) = change {
                let scope = permission.scope
                guard item.sourceRevision == revision - 1, grant.scope == .selection(scope),
                      grant.project == scope.project, selectionGrants[grant.id] == nil,
                      grant.validUntil == permission.validUntil, grant.useLimit == permission.useLimit,
                      (1...32).contains(scope.candidates.count), grant.useLimit > 0, grant.useLimit <= scope.candidates.count,
                      !eligibleCandidates(scope, at: item.sourceRevision).isEmpty,
                      let project = project(scope.project, at: item.sourceRevision),
                      scope.candidates.allSatisfy({ (try? GitHubItem.validate($0, repository: project.repository.name)) != nil }),
                      scope.exclusions.allSatisfy({ (try? GitHubItem($0, repository: project.repository.name)) != nil })
                else { throw DuskError.incompatible }
                selectionGrants[grant.id] = grant
            }
            if case .authorizeAdmission(let permission) = change {
                let id = permission.scope.selection
                guard item.task == nil, !restricted(id), admissionGrants[grant.id] == nil,
                      let choice = selections[id], grant.project == choice.project,
                      grant.scope == .admission(permission.scope), grant.validUntil == permission.validUntil,
                      permission.scope.revision > 0, permission.scope.revision <= choice.revision,
                      (try? permission.scope.agreement.validate()) != nil,
                      grant.useLimit == permission.useLimit, grant.useLimit == 1,
                      permission.scope.head == choice.target.head.commit else { throw DuskError.incompatible }
                admissionGrants[grant.id] = id
            }
            authority += 1
        case .authorizeAssignment(let input):
            // Assignment issues and spends its grant in a single transaction.
            guard !paused, records.intents.contains(where: { $0.operation.uuidString == reference && $0.scope == input.scope })
            else { throw DuskError.incompatible }
            authority += 1
        case .admit(let input):
            guard let task = item.task, reference == task.uuidString else { throw DuskError.incompatible }
            if let prior = admissions[input.selection] {
                guard prior.id.task == task, prior.grant == input.grant else { throw DuskError.incompatible }
            } else {
                // The receipt and its one charge must establish membership
                // even if the review and obligation rows have disappeared.
                let use = GrantUse(grant: input.grant, operation: task, at: item.observedAt)
                guard !paused, admissionGrants[input.grant] == input.selection, !restricted(input.selection),
                      let grant = records.grants.first(where: { $0.id == input.grant }),
                      case .admission(let scope) = grant.scope, grant.expected.settings == settings,
                      grant.issuedAt <= item.observedAt, item.observedAt < grant.validUntil,
                      scope.revision == input.revision, let read = item.observations.first, read.ready, records.uses.contains(use)
                else { throw DuskError.incompatible }
                admissions[input.selection] = (.init(project: grant.project, task: task), grant.id,
                                               input.revision, read.prerequisites, revision)
                authority += 1
            }
        case .refresh(let input):
            guard reference == input.selection.uuidString else { throw DuskError.incompatible }
            if admissions[input.selection] == nil, let proofs = input.requirements,
               var terms = selectionTerms[input.selection]?.last?.terms {
                for proof in proofs {
                    guard let key = try? GitHubItem(proof.issue).key else { throw DuskError.incompatible }
                    if let index = terms.firstIndex(where: { (try? GitHubItem($0.issue).key) == key }) {
                        terms[index] = proof
                    } else {
                        terms.append(proof)
                    }
                }
                selectionTerms[input.selection, default: []].append((revision, terms))
            }
        case .recordAssessment(let input):
            guard reference == input.record.task.uuidString else { throw DuskError.incompatible }
        }
        return []
    }
}

private extension ReceiptSequence {
    /// A full fetch belongs to a completed target update. Related issues
    /// can supply samples independently, including after a failed lookup.
    func checkFetches(_ item: Evidence, change: Change) throws {
        for (id, proof) in item.confirmations ?? [:] where proof.fetchStarted != nil {
            guard let choice = selections[id], selected[id, default: .max] <= item.sourceRevision,
                  item.interruptedIssues?[id] == nil, item.observations.contains(where: choice.matchesTarget)
            else { throw DuskError.incompatible }
            if item.selection == id { continue }
            switch change {
            case .select, .resume: break
            default: throw DuskError.incompatible
            }
            guard item.rechecked.contains(id) else { throw DuskError.incompatible }
            guard let reason = item.holds[id.uuidString] else { continue }
            // Only a later blocker listing can add a hold after a fetch.
            // A conflicting identity stays pinned. The limit is permanent.
            let checks = choice.observation.prerequisites
            guard choice.target.issueID != nil,
                  (reason == .identity && checks.contains { $0.issueID != nil })
                    || (reason == .prerequisiteLimit && checks.count == Requirement.limit && choice.gap == reason)
            else { throw DuskError.incompatible }
        }
    }

    /// Resume visits each selection once. A held member can have a failed
    /// lookup or a returned observation that failed identity checks.
    mutating func checkResume(_ item: Evidence) throws {
        var unmatched = item.observations.count
        var failures = 0
        for id in item.rechecked {
            guard let choice = selections[id] else { throw DuskError.incompatible }
            let reads = item.observations.filter(choice.matchesTarget)
            guard reads.count <= 1 else { throw DuskError.incompatible }
            unmatched -= reads.count
            // A later listing can impose a hold after a successful fetch.
            // The completed read still had to retain the established keys.
            if let read = reads.first, item.holds[id.uuidString] == nil || item.confirmations?[id]?.fetchStarted != nil {
                try checkPrerequisites(read, for: id)
            } else if item.holds[id.uuidString] != nil {
                if reads.isEmpty && item.interruptedIssues?[id] == nil { failures += 1 }
            } else {
                // The writer records a reason for each failed resume lookup.
                // An earlier restriction cannot stand in for that result.
                throw DuskError.incompatible
            }
        }
        guard unmatched >= 0, unmatched <= failures else { throw DuskError.incompatible }
    }

    // Registration can add a project later. Its current repository alone
    // cannot show that discovery could use it at an earlier revision.
    func project(_ id: String, at source: Int) -> Project? {
        guard let project = records.projects.first(where: { $0.id == id }),
              sources[source].projects.contains(where: { $0.id == id && $0.repository == project.repository.name })
        else { return nil }
        return project
    }

    /// Check the designation against the observation at its discovery position.
    /// An issue alone resolves through a reverse link. An explicit pair names both objects.
    func matches(_ candidate: Candidate, _ read: ReviewObservation, in project: Project) -> Bool {
        let repository = project.repository
        guard read.target.repository == repository.id, read.target.issueID == read.issue?.id,
              (try? GitHubItem.validate(candidate, repository: repository.name)) != nil,
              let item = try? GitHubItem(candidate.item) else { return false }
        if let pull = candidate.pullRequest {
            return item.number == read.issue?.number && (try? GitHubItem(pull).number) == read.target.number
        }
        return (item.kind != .issues && item.number == read.target.number)
            || (item.kind != .pull && item.number == read.issue?.number)
    }

    /// Apply only restrictions already recorded when this choice was made.
    /// An exclusion on an indirect alias needs the completed read.
    func restricted(_ candidate: Candidate, in project: String, at source: Int, read: ReviewObservation? = nil) -> Bool {
        var numbers = candidate.numbers
        if let read { numbers.formUnion(read.numbers) }
        for choice in records.selections where choice.project == project && selected[choice.id, default: .max] <= source {
            let aliases = choice.candidate.numbers.union(choice.observation.numbers)
            if !numbers.isDisjoint(with: aliases) { numbers.formUnion(aliases) }
        }
        return revoked.contains { id, revision in
            guard revision <= source, let grant = selectionGrants[id], grant.project == project,
                  case .selection(let scope) = grant.scope,
                  read != nil || scope.exclusions.isEmpty, numbers.isDisjoint(with: scope.excludedNumbers)
            else { return false }
            return scope.candidates.contains { !numbers.isDisjoint(with: $0.numbers) }
        }
    }

    func eligibleCandidates(_ scope: SelectionScope, at source: Int) -> [Candidate] {
        let excluded = scope.excludedNumbers
        return scope.candidates.filter {
            $0.numbers.isDisjoint(with: excluded) && !restricted($0, in: scope.project, at: source)
        }
    }

    /// A verified delivery needs terms available when the read began.
    /// An installed headed delivery can be checked again without new terms.
    func checkVerifiedInputs(_ read: ReviewObservation, terms: [Requirement],
                             pins: [String: Check.Delivery] = [:]) throws {
        for check in read.prerequisites where check.outcome == .mergedDelivery && check.verified {
            guard let delivery = check.delivery, let head = delivery.head else {
                throw DuskError.incompatible
            }
            let installed = pins[check.requirement]
            let headed = installed?.item == delivery.item && installed?.head == head
            let supplied = terms.contains { term in
                guard let item = term.delivery else { return false }
                return (try? GitHubItem(term.issue).key) == check.requirement
                    && (try? GitHubItem(item).key) == delivery.item && term.head == head
            }
            guard headed || supplied else { throw DuskError.incompatible }
        }
    }

    func checkVerifiedInputs(_ read: ReviewObservation, supplied: [Requirement],
                             choice: Selection, source: Int) throws {
        let terms = selectionTerms[choice.id]?.last(where: { $0.revision <= source })?.terms
            ?? choice.candidate.requirements
        let pins = revisions[choice.id]?.checkpoint(at: source)?.pins ?? [:]
        try checkVerifiedInputs(read, terms: terms + supplied, pins: pins)
    }

    /// A refresh can supply proof for a new blocker. The accepted keys
    /// stay fixed even when a later read cannot verify their deliveries.
    mutating func checkAmendment(_ request: Refresh, for choice: Selection, item: Evidence) throws {
        guard let proofs = request.requirements, !proofs.isEmpty, let prior = request.revision,
              prior > 0, prior <= choice.revision else { throw DuskError.incompatible }
        var supplied = choice.candidate
        supplied.requirements = proofs
        guard let repository = project(choice.project, at: item.sourceRevision)?.repository.name,
              (try? GitHubItem.validate(supplied, repository: repository)) != nil
        else { throw DuskError.incompatible }
        // Only a source at or after admission has a charged revision and
        // immutable terms. A later admission cannot constrain an earlier read.
        guard let basis = try revisions[choice.id]?.basis(at: item.sourceRevision, revision: prior),
              let accepted = admissions[choice.id] else { return }
        guard prior > accepted.revision else { throw DuskError.incompatible }
        let reconciled = item.selection == choice.id && item.gap == nil
        let returned = item.observations.first?.prerequisites ?? []
        let confirmations = item.confirmations?[choice.id]?.deliveries ?? [:]
        if reconciled {
            for (key, confirmation) in confirmations {
                guard let check = returned.first(where: { $0.requirement == key && $0.verified }),
                      let delivery = check.delivery, delivery.item == confirmation.delivery.item,
                      !delivery.conflicts(with: confirmation.delivery),
                      check.issueID == nil || check.issueID == confirmation.issueID
                else { throw DuskError.incompatible }
            }
        }
        for proof in proofs {
            guard proof.outcome == .mergedDelivery, let key = try? GitHubItem(proof.issue).key,
                  let pull = proof.delivery, let delivery = try? GitHubItem(pull).key, let head = proof.head,
                  !accepted.prerequisites.contains(where: { $0.requirement == key }),
                  basis.permits(key, delivery: delivery, head: head, revision: prior,
                                retained: Set(choice.observation.prerequisites.map(\.requirement)))
            else { throw DuskError.incompatible }
            // A failed lookup can still identify the queried delivery. It
            // must belong to this request, even when the proof was reduced.
            if let progress = item.interruptedIssues?[choice.id],
               let detail = progress.dependencies[key] {
                if let observed = detail.delivery, observed.item != delivery { throw DuskError.incompatible }
                if let failed = detail.failedItem, failed != delivery { throw DuskError.incompatible }
                if let expected = detail.rejectedHead, expected != head { throw DuskError.incompatible }
            }
            if let check = returned.first(where: { $0.requirement == key }),
               let observed = check.delivery {
                guard observed.item == delivery, !check.verified || observed.head == head
                else { throw DuskError.incompatible }
            }
            // When reconciliation fails the observation can be partial.
            if reconciled {
                // A verified delivery stays pinned even if its issue reopens.
                // Read orders can differ. Older evidence can omit the merge.
                let checks = returned.filter { $0.requirement == key }
                guard checks.count == 1, let check = checks.first, check.verified,
                      let pin = check.delivery, pin.item == delivery, pin.head == head,
                      let retained = choice.observation.prerequisites.first(where: { $0.requirement == key })
                else { throw DuskError.incompatible }
                let issue = check.issueID ?? confirmations[key]?.issueID
                if let current = retained.issueID, let issue, current != issue { throw DuskError.incompatible }
                if let current = retained.delivery, current.item != delivery || pin.conflicts(with: current) {
                    throw DuskError.incompatible
                }
                for merge in [pin.merge, retained.delivery?.merge, confirmations[key]?.delivery.merge].compactMap({ $0 }) {
                    guard check.evidence == Check.Delivery.evidence(item: delivery, head: head, merge: merge)
                    else { throw DuskError.incompatible }
                }
            }
        }
    }

    /// A new blocker can appear and a verified delivery can become pending.
    /// Compare the accepted keys and pins, leaving fresh read times alone.
    func checkPrerequisites(_ read: ReviewObservation, for id: UUID) throws {
        guard let accepted = admissions[id] else { return }
        guard revisions[id]?.respectsPins(read) != false else { throw DuskError.incompatible }
        for old in accepted.prerequisites {
            let matches = read.prerequisites.filter { $0.requirement == old.requirement }
            guard matches.count == 1, let check = matches.first,
                  old.issueID == nil || old.issueID == check.issueID || (!check.verified && check.issueID == nil)
            else { throw DuskError.incompatible }
            guard let pin = old.delivery else { continue }
            if let delivery = check.delivery {
                guard pin.item == delivery.item, !pin.conflicts(with: delivery) else { throw DuskError.incompatible }
                // Older receipts carry the merge only in the verified evidence.
                if let head = pin.head, let merge = delivery.merge, old.outcome == .mergedDelivery {
                    guard Check.Delivery.evidence(item: pin.item, head: head, merge: merge) == old.evidence
                    else { throw DuskError.incompatible }
                }
            }
            if check.verified, pin.head != nil {
                guard check.delivery?.head == pin.head, check.outcome == old.outcome, check.evidence == old.evidence
                else { throw DuskError.incompatible }
            }
        }
    }

    /// Discovery checks existing reviews before choosing a winner. The first
    /// failed lookup can also identify a peer, even without a completed read.
    func checkPeers(_ candidates: [Candidate], in project: String, item: Evidence,
                    possibleRetry: Bool, visits: inout [UUID: PeerVisits]) throws -> Set<UUID> {
        let checked = Set(item.rechecked)
        var uncertain = Set<UUID>()
        let reads = item.observations
        let failed = candidates.dropFirst(reads.count).first
        var required = Set<UUID>()
        for choice in records.selections where choice.project == project {
            let id = choice.id
            guard selected[id, default: .max] <= item.sourceRevision else { continue }
            let known = choice.candidate.numbers.union(choice.observation.numbers)
            let checks = reads.indices.filter {
                !known.isDisjoint(with: candidates[$0].numbers) || choice.observation.overlaps(reads[$0])
            }
            let interrupted = failed.map {
                item.interruptedIssues?[id] != nil || !known.isDisjoint(with: $0.numbers)
            } ?? false
            guard interrupted || !checks.isEmpty else { continue }
            required.insert(id)
            var conflicts: [Int] = []
            var compatible: [Int] = []
            for position in checks {
                let read = reads[position]
                // A comparison across positions can rule out a winner.
                // Only a conflict within this visit rules out its update.
                let disputed = item.deliveryConflicts?.contains { $0.proof == position && $0.peer == position }
                if !choice.matchesTarget(read) || disputed == true
                    || (admissions[id] != nil && candidates[position].requirements != choice.candidate.requirements) {
                    conflicts.append(position)
                } else if (try? checkPrerequisites(read, for: id)) != nil {
                    compatible.append(position)
                }
            }
            visits[id] = PeerVisits(count: checks.count + (interrupted ? 1 : 0), compatible: compatible,
                                    conflicts: conflicts, interrupted: interrupted, mayReduce: possibleRetry)
            if !checked.contains(id) {
                guard possibleRetry else { throw DuskError.incompatible }
                // Loss, clearance and recurrence each advance the selection.
                // A shorter history with a current hold rules out that sequence.
                if !interrupted, let bound = revisions[id],
                   choice.gap == nil || choice.revision - (bound.minimum + bound.reserved) >= 2,
                   compatible.count == checks.count {
                    uncertain.insert(id)
                }
                continue
            }
            if interrupted {
                guard item.confirmations?[id]?.fetchStarted == nil else { throw DuskError.incompatible }
                continue
            }
            if item.holds[id.uuidString] != nil && item.confirmations?[id]?.fetchStarted == nil { continue }
            guard compatible.count == checks.count else { throw DuskError.incompatible }
        }
        // A related issue can carry a fingerprint or an existing hold, but
        // it cannot supply a full check of an unrelated pull request.
        for id in checked.subtracting(required) {
            let proof = item.confirmations?[id]
            guard proof?.fetchStarted == nil,
                  item.holds[id.uuidString] == nil || proof?.fingerprint != nil || proof?.samples?.isEmpty == false
            else { throw DuskError.incompatible }
        }
        return uncertain
    }

    /// A later refresh may add a blocker. Only a blocker known by the
    /// earlier attempt could have extended its discovery requirements.
    mutating func recordDependencies(_ item: Evidence, for choice: Selection) {
        let id = choice.id
        var keys = Set<String>()
        if item.selection == id && item.gap == nil || item.confirmations?[id]?.fetchStarted != nil {
            for read in item.observations where choice.matchesTarget(read) {
                for check in read.prerequisites where check.outcome == .mergedDelivery {
                    keys.insert(check.requirement)
                }
            }
        }
        if let partial = item.interruptedIssues?[id], partial.sameIssue(as: choice) {
            keys.formUnion(partial.blockers.keys)
        }
        for key in keys where dependencies[id]?[key] == nil {
            dependencies[id, default: [:]][key] = revision
        }
    }

    /// A retry drops a batch when it reads the issue again, even through
    /// another PR's blocker list or an interrupted dependency lookup.
    func resampled(_ peer: Selection, key: String, issue: IssueDigest, in item: Evidence) -> Bool {
        if item.interruptedIssues?.values.contains(where: {
            $0.sameIssue(as: peer) || $0.blockers[key] == issue.id || $0.dependencies[key]?.issueID == issue.id
        }) == true { return true }
        for (position, read) in item.observations.enumerated() {
            if read.target.repository == peer.target.repository && read.issue?.id == issue.id
                && read.issue?.number == issue.number { return true }
            for (index, check) in read.prerequisites.enumerated() where check.requirement == key && check.issueID == issue.id {
                if check.outcome == .mergedDelivery { return true }
                if read.issue != nil && item.listed(at: position, check: index) != false { return true }
            }
        }
        return false
    }

    func couldCarry(_ item: Evidence, from earlier: Int, candidates: [Candidate], in project: Project) -> Bool {
        if let prior = item.priorComparison, prior.sourceRevision > 0, prior.sourceRevision <= earlier,
           sources[prior.sourceRevision].expected == sources[earlier].expected {
            return true
        }
        // Registration fixes repository and account together. Cross-project
        // issue details are available only through the same account.
        let mappings = sources[earlier].projects
        guard mappings.contains(where: { $0.id == project.id && $0.account == project.account }) else { return false }
        return records.selections.contains { peer in
            guard selected[peer.id, default: .max] <= earlier, let issue = peer.observation.issue,
                  peer.target.issueID == issue.id, let mapped = self.project(peer.project, at: earlier),
                  mapped.repository.id == peer.target.repository, mapped.account == project.account,
                  mappings.contains(where: { $0.id == mapped.id && $0.account == mapped.account })
            else { return false }
            let key = "\(mapped.repository.name)#\(issue.number)"
            guard !resampled(peer, key: key, issue: issue, in: item) else { return false }
            return candidates.contains { candidate in
                if peer.project == project.id && matches(candidate, peer.observation, in: project) { return true }
                if candidate.requirements.contains(where: {
                    $0.outcome == .mergedDelivery && (try? GitHubItem($0.issue).key) == key
                }) { return true }
                // The retry can lose a link. Only a prior selection can
                // establish that this pull was already unlinked. Discovery
                // reads the native list before checking term capacity.
                guard let known = records.selections.first(where: {
                    $0.project == project.id && selected[$0.id, default: .max] <= earlier
                        && !$0.observation.numbers.isDisjoint(with: candidate.numbers)
                }) else { return true }
                if known.candidate.requirements == candidate.requirements,
                   (dependencies[known.id]?[key] ?? .max) <= earlier { return true }
                return known.target.issueID != nil
            }
        }
    }

    /// The failed candidate overwrites an earlier target mismatch. The writer
    /// then applies completed issue listings, which can restore an identity hold.
    /// Delivery details apply only to the pull that supplied them.
    func canConflict(with choice: Selection, in item: Evidence, candidates: [Candidate],
                     interrupted: ObservationProgress?, allowNomination: Bool) -> Bool {
        let prior = revisions[choice.id]
        var identities = prior?.issues ?? [:]
        var deliveries = prior?.pins ?? [:]
        for check in prior?.checks ?? [] {
            if identities[check.requirement] == nil { identities[check.requirement] = check.issueID }
            if deliveries[check.requirement] == nil { deliveries[check.requirement] = check.delivery }
        }
        func conflicts(_ key: String, issue: String?, delivery: Check.Delivery? = nil) -> Bool {
            if let issue, let known = identities[key], known != issue { return true }
            if let delivery, let known = deliveries[key] {
                return known.item != delivery.item || known.conflicts(with: delivery)
            }
            return false
        }
        for (position, read) in item.observations.enumerated() {
            let own = read.target.repository == choice.target.repository && read.target.pullID == choice.target.pullID
            guard read.target.repository == choice.target.repository, let issue = read.issue,
                  issue.id == choice.target.issueID, issue.number == choice.observation.issue?.number
            else { continue }
            for (index, check) in read.prerequisites.enumerated() {
                let listed = item.listed(at: position, check: index)
                // An absent mask leaves listing membership unresolved. A zero
                // bit rules it out, even when the read names the same issue.
                guard listed != false else { continue }
                let nominated = own && choice.matchesTarget(read)
                    && candidates[position].requirements == choice.candidate.requirements
                if conflicts(check.requirement, issue: check.issueID) {
                    return true
                }
                // An unmasked check can be the earlier native listing when
                // this read names the same issue. A zero bit rules it out.
                if listed == true || (listed == nil && (check.outcome == .mergedDelivery
                    || (check.outcome == nil && check.issueID != nil)))
                    || (own && choice.matchesTarget(read)) {
                    identities[check.requirement] = identities[check.requirement] ?? check.issueID
                    if nominated { deliveries[check.requirement] = deliveries[check.requirement] ?? check.delivery }
                }
            }
        }
        if let interrupted {
            if interrupted.sameIssue(as: choice),
               interrupted.blockers.contains(where: { conflicts($0.key, issue: $0.value) }) { return true }
            if interrupted.samePull(as: choice),
               interrupted.dependencies.contains(where: {
                   conflicts($0.key, issue: $0.value.issueID,
                             delivery: allowNomination ? $0.value.delivery : nil)
               }) { return true }
        }
        // Before admission the receipt sequence does not have a charged observation as a baseline.
        // Leave an unresolved identity possible if an applicable read could have supplied it.
        guard prior == nil else { return false }
        return interrupted.map {
            ($0.sameIssue(as: choice) && !$0.blockers.isEmpty)
                || ($0.samePull(as: choice) && !$0.dependencies.isEmpty)
        } ?? false
    }

    /// A delegated search stops at the first failure. A bare number can
    /// resolve through a reverse link. An explicit PR fixes the pull number.
    func checkInterruption(_ candidate: Candidate, candidates: [Candidate], in project: Project,
                           item: Evidence, mayReduce: Bool) throws {
        // A retry can explain a missing visit or retain a prior restriction.
        // A carried fingerprint cannot supply a new cause for the failure.
        for id in item.rechecked {
            guard let choice = selections[id], choice.project == project.id,
                  selected[id, default: .max] <= item.sourceRevision else { continue }
            let progress = item.interruptedIssues?[id]
            let known = choice.candidate.numbers.union(choice.observation.numbers)
            guard progress != nil || !known.isDisjoint(with: candidate.numbers) else { continue }
            guard let reason = item.holds[id.uuidString] else {
                // A newer selection update can retain the old proposal's
                // listed blocker without carrying its failed lookup's hold.
                if mayReduce, item.sourceRevision < revision - 1,
                   priorHolds[id] == nil,
                   let progress, progress.sameIssue(as: choice),
                   let order = progress.issueReadOrder,
                   let state = revisions[id],
                   (state.checkpoint(at: item.sourceRevision).map { source in
                       state.minimum > source.minimum || state.relatedUpdates > source.relatedUpdates
                           || state.admissionAssessmentOrder.map { $0 > order } == true
                   } ?? (admissions[id].map { admission in
                       admission.admittedAt > item.sourceRevision
                           && state.admissionAssessmentOrder.map { $0 > order } == true
                   } ?? false)),
                   progress.blockers.contains(where: { key, issue in
                       !state.checks.contains(where: { $0.requirement == key })
                           && state.listedChecks[key] == nil && state.retainedPending[key] == nil
                           && (state.issues[key] == nil || state.issues[key] == issue)
                           && choice.observation.prerequisites.contains {
                               $0.requirement == key && $0.issueID == issue && $0.outcome == .mergedDelivery
                           }
                   }) {
                    continue
                }
                if item.confirmations?[id]?.fetchStarted == nil { throw DuskError.incompatible }
                continue
            }
            guard reason != item.gap else { continue }
            if mayReduce && priorHolds[id] == reason { continue }
            if reason == .prerequisiteLimit && choice.gap == reason { continue }
            if reason == .identity && canConflict(with: choice, in: item, candidates: candidates, interrupted: progress,
                                                  allowNomination: candidate.requirements == choice.candidate.requirements) {
                continue
            }
            if mayReduce && reason == .observation && (progress?.samePull(as: choice) == true
                || item.observations.contains(where: choice.matchesTarget)) { continue }
            throw DuskError.incompatible
        }
        guard let interrupted = item.interruptedIssues, let first = interrupted.values.first else { return }
        // Discovery fans one failed lookup out to its recipients. Resume
        // uses a separate lookup per selection and never enters this check.
        for progress in interrupted.values.dropFirst() {
            guard progress.repository == first.repository, progress.pullID == first.pullID,
                  progress.number == first.number, progress.issue == first.issue,
                  progress.issueReadOrder == first.issueReadOrder, progress.blockers == first.blockers,
                  progress.dependencies.count == first.dependencies.count else { throw DuskError.incompatible }
            for (key, detail) in progress.dependencies {
                guard let other = first.dependencies[key], detail.issueID == other.issueID,
                      detail.closed == other.closed, detail.readOrder == other.readOrder,
                      detail.pullReadOrder == other.pullReadOrder, detail.linkReadOrder == other.linkReadOrder,
                      detail.delivery == other.delivery, detail.failedItem == other.failedItem,
                      detail.rejectedHead == other.rejectedHead, detail.merge == other.merge
                else { throw DuskError.incompatible }
            }
        }
        // A surviving issue read or pull number also identifies missing
        // recipients. Early mapping failures can leave both unknown.
        for choice in records.selections where selected[choice.id, default: .max] <= item.sourceRevision {
            if first.sameIssue(as: choice)
                || (first.repository == choice.target.repository && first.number == choice.target.number) {
                guard interrupted[choice.id] != nil else { throw DuskError.incompatible }
            }
        }
        guard let subject = try? GitHubItem(candidate.item) else { throw DuskError.incompatible }
        let pull = candidate.pullRequest.flatMap { try? GitHubItem($0).number }
            ?? (subject.kind == .pull ? subject.number : nil)
        for (id, progress) in interrupted {
            guard let choice = selections[id], selected[id, default: .max] <= item.sourceRevision,
                  progress.repository == project.repository.id else { throw DuskError.incompatible }
            if let pull, let actual = progress.number, pull != actual { throw DuskError.incompatible }
            if let linked = progress.issue, candidate.pullRequest != nil || subject.kind == .issues
                || (subject.kind == nil && progress.number != nil && progress.number != subject.number) {
                guard linked.number == subject.number else { throw DuskError.incompatible }
            }
            // Mapping can fail before discovery knows either name.
            let early = progress.number == nil && progress.issue == nil && choice.project == project.id
                && !choice.observation.numbers.isDisjoint(with: candidate.numbers)
            guard early || progress.sameIssue(as: choice)
                    || (progress.repository == choice.target.repository && progress.number == choice.target.number)
            else { throw DuskError.incompatible }
        }
    }

    mutating func checkChoice(_ input: Choice, reply: Reply, item: Evidence,
                     visits: inout [UUID: PeerVisits]) throws -> Set<UUID> {
        let committed = reply.kind == .committed
        let reads = item.observations
        let fresh = item.confirmations?.values.contains { $0.fetchStarted != nil } == true
        // Validation can stop discovery altogether. A retry can still carry
        // an earlier issue fingerprint without having read the target again.
        guard committed || !reads.isEmpty || item.gap != nil || item.interruptedIssues?.isEmpty == false || fresh
        else { return [] }
        let source = item.sourceRevision
        let basis = sources[source]
        guard input.expected == basis.expected, let project = project(input.project, at: source)
        else { throw DuskError.incompatible }

        let reduced = reducedRefusal(reply, change: .select(input), item: item)

        func available(_ grant: Grant) -> Bool {
            // Discovery and commit have their own clocks. An interrupted
            // search stops before the decision checks the grant's interval.
            let timed = grant.issuedAt <= item.observedAt && item.observedAt < grant.validUntil
            return grant.project == input.project && grant.expected.settings == basis.expected.settings
                && grant.expected.authority < basis.expected.authority && !basis.paused
                && revoked[grant.id, default: .max] > source
                && selectionUses[grant.id, default: []].filter { $0 <= source }.count < grant.useLimit
                && (timed || reduced || (!committed && item.gap != nil))
        }

        let candidates: [Candidate]
        let delegation: (Grant, SelectionScope)?
        switch (input.candidate, input.grant) {
        case (let single?, nil):
            guard (try? GitHubItem.validate(single, repository: project.repository.name)) != nil
            else { throw DuskError.incompatible }
            delegation = nil
            candidates = [single]
        case (nil, let id?):
            guard let named = selectionGrants[id], available(named), case .selection(let scope) = named.scope
            else { throw DuskError.incompatible }
            delegation = (named, scope)
            candidates = eligibleCandidates(scope, at: source)
        default: throw DuskError.incompatible
        }
        guard !candidates.isEmpty, reads.count <= candidates.count,
              (reads.count < candidates.count) == (!committed && item.gap != nil),
              zip(candidates, reads).allSatisfy({ matches($0, $1, in: project) })
        else { throw DuskError.incompatible }
        for (candidate, read) in zip(candidates, reads) {
            try checkVerifiedInputs(read, terms: candidate.requirements)
        }
        // A completed choice resolves every eligible number. A retry can
        // stop before reaching a designation its earlier attempt resolved.
        func alternatives(to named: Grant, scope: SelectionScope) -> [Grant] {
            guard named.useLimit > 1 else { return [] }
            var unresolved = Set<Int>()
            let resolved = scope.candidates.map { candidate -> Candidate in
                guard candidate.pullRequest == nil, let item = try? GitHubItem(candidate.item), item.kind == nil,
                      let index = candidates.firstIndex(of: candidate) else { return candidate }
                let read = reads.indices.contains(index) ? reads[index] : records.selections.first {
                    $0.project == project.id && selected[$0.id, default: .max] <= source
                        && $0.observation.numbers.contains(item.number)
                }?.observation
                guard let read else {
                    unresolved.insert(item.number)
                    return candidate
                }
                let kind = read.target.number == item.number ? "pull" : "issues"
                return Candidate(item: "https://github.com/\(item.repository)/\(kind)/\(item.number)",
                                 requirements: candidate.requirements, priority: candidate.priority, order: candidate.order)
            }
            let requested = SelectionScope(project: scope.project, candidates: resolved, exclusions: scope.exclusions)
            return selectionGrants.values.filter { grant in
                guard grant.useLimit > 1, grant.id.uuidString < named.id.uuidString, available(grant),
                      case .selection(let other) = grant.scope else { return false }
                if committed || unresolved.isEmpty { return other.equivalent(to: requested) }
                // An unknown kind can leave a retry possible. It can never
                // establish a charge or override a known PR or issue.
                let possible = other.candidates.map { candidate -> Candidate in
                    guard candidate.pullRequest == nil, let item = try? GitHubItem(candidate.item),
                          unresolved.contains(item.number) else { return candidate }
                    return Candidate(item: item.key, requirements: candidate.requirements,
                                     priority: candidate.priority, order: candidate.order)
                }
                return SelectionScope(project: other.project, candidates: possible, exclusions: other.exclusions)
                    .equivalent(to: requested)
            }
        }

        var possibleRetry = false
        if !reduced, let gap = item.gap, !committed {
            // Discovery stops before ranking. An interrupted retry can
            // keep this error even when commit discards the peer checks.
            guard reply.message == gap.rawValue else { throw DuskError.incompatible }
            if let (named, scope) = delegation, !fresh {
                // While permission and settings stay fixed, a selection
                // can make a previously unknown link known. Between those
                // changes, peer membership and known dependencies only grow.
                var boundaries = Set([source - 1])
                let numbers = Set(scope.candidates.flatMap(\.numbers))
                for choice in records.selections where choice.project == project.id {
                    guard let created = selected[choice.id], created < source,
                          !choice.observation.numbers.isDisjoint(with: numbers) else { continue }
                    boundaries.insert(created - 1)
                }
                possibleRetry = boundaries.contains { earlier in
                    guard sources[earlier].expected == input.expected else { return false }
                    let eligible = eligibleCandidates(scope, at: earlier)
                    return !eligible.isEmpty && couldCarry(item, from: earlier, candidates: eligible, in: project)
                }
                // Without a write, an earlier chargeable candidate and a
                // shorter equivalent grant can still account for the retry.
                if !possibleRetry, alternatives(to: named, scope: scope).contains(where: { other in
                    other.issuedAt < named.validUntil && named.issuedAt < other.validUntil
                        && (other.issuedAt > named.issuedAt || other.validUntil < named.validUntil)
                }), candidates.contains(where: { candidate in
                    !records.selections.contains { peer in
                        peer.project == project.id && selected[peer.id, default: .max] <= source
                            && !peer.observation.numbers.isDisjoint(with: candidate.numbers)
                    }
                }) {
                    possibleRetry = couldCarry(item, from: source, candidates: candidates, in: project)
                }
            }
        }
        if reads.count < candidates.count {
            try checkInterruption(candidates[reads.count], candidates: candidates, in: project,
                                  item: item, mayReduce: reduced || possibleRetry)
        }
        // A writer that reduces a stale or expired proposal can retain
        // edits and restrictions. It never transfers a successful fetch.
        if reduced {
            guard !fresh else { throw DuskError.incompatible }
            return []
        }
        let uncertain = try checkPeers(candidates, in: project.id, item: item,
                                       possibleRetry: possibleRetry, visits: &visits)
        guard committed else {
            // A direct designation skips ranking. A unique successful
            // match returns the existing selection, even if it is pending.
            if let single = input.candidate, let read = reads.first {
                let existing = records.selections.filter {
                    $0.project == project.id && selected[$0.id] != nil && $0.observation.overlaps(read)
                }
                if existing.count == 1, let peer = existing.first, peer.matchesTarget(read),
                   item.holds[peer.id.uuidString] == nil, peer.candidate.requirements == single.requirements {
                    throw DuskError.incompatible
                }
            }
            return uncertain
        }
        guard let reference = reply.reference, let id = UUID(uuidString: reference), id.uuidString == reference,
              let choice = selections[id], choice.project == project.id else { throw DuskError.incompatible }
        guard let created = item.selection else {
            guard input.grant == nil, selected[id] != nil, item.rechecked.contains(id),
                  item.holds[reference] == nil, let read = reads.first, choice.matchesTarget(read)
            else { throw DuskError.incompatible }
            return []
        }

        // Pending proof edits can change requirements after selection. The
        // original designation, ranking inputs and charged operation stay fixed.
        guard created == id, selected[id] == nil, choice.selectedAt == item.observedAt,
              item.sourceRevision == revision - 1,
              let (winner, value) = zip(candidates, reads).first(where: { candidate, read in
                  candidate.item == choice.candidate.item && candidate.pullRequest == choice.candidate.pullRequest
                      && candidate.order == choice.candidate.order && candidate.priority == choice.candidate.priority
                      && choice.matchesTarget(read)
              }), !records.selections.contains(where: {
                  selected[$0.id] != nil && $0.project == project.id && $0.observation.overlaps(value)
              }) else { throw DuskError.incompatible }
        selectionTerms[id, default: []].append((revision, winner.requirements))
        guard let (named, scope) = delegation else {
            guard choice.grant == nil else { throw DuskError.incompatible }
            return []
        }
        guard value.ready, value.target.state == .open, value.numbers.isDisjoint(with: scope.excludedNumbers),
              !restricted(winner, in: project.id, at: item.sourceRevision, read: value) else { throw DuskError.incompatible }

        let charge = alternatives(to: named, scope: scope).map(\.id).min { $0.uuidString < $1.uuidString } ?? named.id
        guard choice.grant == charge, records.uses.contains(GrantUse(grant: charge, operation: id, at: item.observedAt))
        else { throw DuskError.incompatible }
        return []
    }
}

/// Start at the first admission that used the grant. A later request may
/// refer to the same task long after the permission expired.
private struct SelectionHistory {
    let task: ReviewTask
    let selection: Selection
    private var issued = false
    private var lastRevision = 0
    private var latestSample: Int64
    private var confirmations = Set<UInt64>()
    private var held: DuskError?
    private var visibleHold: DuskError?
    private var datedLoss: (index: Int, revision: Int)?
    private var unconfirmedRecovery = false
    private var events: [ObligationHistory.Event] = []

    init(_ review: Inspection.Review) {
        task = review.task
        selection = review.selection
        latestSample = task.acceptedAt
    }

    // ReceiptSequence verified the grant and charge for every admission.
    // A surviving task also has to match the original terms and proof samples.
    private mutating func anchor(_ receipt: SelectionReceipt) throws {
        let item = receipt.item
        let reply = receipt.reply
        if case .authorizeAdmission(let permission) = receipt.change,
           reply.kind == .committed, reply.reference == task.admissionGrant.uuidString {
            guard !issued, permission.scope.selection == selection.id, permission.scope.agreement == task.agreement
            else { throw DuskError.incompatible }
            issued = true
        }
        guard item.task != nil || reply.reference == task.id.uuidString else { return }
        guard issued, case .admit(let admission) = receipt.change, reply.kind == .committed,
              item.task == task.id, item.observedAt == task.acceptedAt,
              admission.grant == task.admissionGrant, admission.expected.settings == task.settingsRevision,
              let original = item.observations.first, original.prerequisites.count == task.prerequisites.count
        else { throw DuskError.incompatible }

        // The task keeps each earlier proof's read order. Its wire representation
        // carries the merge in the evidence, while a stored read may also name it.
        var observed = original
        try observed.restoreVerifiedMerges(for: selection.id, tasks: [task])
        for (var check, accepted) in zip(observed.prerequisites, task.prerequisites) {
            check.proofReadOrder = accepted.proofReadOrder
            if check.outcome == .mergedDelivery, accepted.delivery?.merge == nil { check.delivery?.merge = nil }
            guard check.verified, check == accepted else { throw DuskError.incompatible }
        }
        lastRevision = receipt.reference.revision
    }

    mutating func observe(_ receipt: SelectionReceipt, through cutoff: Date) throws {
        let item = receipt.item
        let ref = receipt.reference
        let direct = item.selection == selection.id
        if lastRevision == 0 {
            if let start = item.confirmations?[selection.id]?.fetchStarted { confirmations.insert(start) }
            if direct { try anchor(receipt) }
            return
        }

        // A stale proposal can impose a real hold. Its sample cannot date a
        // loss across an intervening check, even if both show the same second.
        let current = item.sourceRevision >= lastRevision
        // A failed lookup can bind a new fact without restoring coverage.
        // The existing loss date survives until a credible recovery.
        let datesLoss = held == nil && current && item.observedAt >= latestSample
        lastRevision = ref.revision
        latestSample = max(latestSample, item.observedAt)
        let source = "Selection \(selection.id), source revision \(item.sourceRevision), "
            + "receipt revision \(ref.revision) (\(ref.request), \(receipt.reply.kind.rawValue))."
        let time = Date(timeIntervalSince1970: Double(item.observedAt))
        if let reason = direct ? item.gap : item.holds[selection.id.uuidString] {
            held = reason
            unconfirmedRecovery = false
            if datesLoss { datedLoss = (events.count, ref.revision) }
            if time <= cutoff { visibleHold = reason }
            events.append(.init(kind: .lostCoverage, occurred: nil, verified: time,
                                evidence: "\(reason.rawValue) \(source)", receipt: (ref.revision, datesLoss)))
            return
        }

        // A fingerprint can arrive from a peer. Only a fresh read of this
        // target can settle its hold, even if a prerequisite still needs work.
        let proof = item.confirmations?[selection.id]
        let fresh = proof?.fetchStarted.map { confirmations.insert($0).inserted } ?? false
        guard current, held != nil, held != .prerequisiteLimit else { return }
        if !direct {
            // Only selection and resume can refresh a peer's whole target.
            // Related issue reads and stale refusals can still supply a hold.
            switch receipt.change {
            case .select, .resume: break
            default: return
            }
            guard item.observations.contains(where: selection.matchesTarget) else {
                // A keyed fetch claims a full read. A fingerprint alone may
                // belong to an issue mentioned by another selection.
                if proof?.fetchStarted != nil { throw DuskError.incompatible }
                return
            }
        }
        guard fresh, item.sourceRevision == ref.revision - 1,
              selection.reverseIssueNumber == nil || proof?.reverse != nil else {
            questionRecovery()
            return
        }
        datedLoss = nil
        unconfirmedRecovery = false
        held = nil
        if time <= cutoff { visibleHold = nil }
        events.append(.init(kind: .restoredCoverage, occurred: nil, verified: time,
                            evidence: "Selection checked again. \(source)", receipt: (ref.revision, false)))
    }

    mutating func questionRecovery() {
        guard held != nil, held != .prerequisiteLimit else { return }
        // Keep the detection and its reason. A possible recovery breaks
        // continuity even when another loss later repeats the same reason.
        unconfirmedRecovery = true
        if let datedLoss {
            let loss = events[datedLoss.index]
            events[datedLoss.index] = .init(kind: loss.kind, occurred: loss.occurred, verified: loss.verified,
                                           evidence: loss.evidence, receipt: (datedLoss.revision, false))
            self.datedLoss = nil
        }
    }

    func apply(to facts: inout ReportProjection.Facts) throws {
        guard lastRevision > 0, held == nil || held == selection.gap || (unconfirmedRecovery && selection.gap == nil)
        else { throw DuskError.incompatible }
        let name = "Selection check for PR #\(task.target.number) (\(task.target.pullID) at \(task.target.head.commit))"
        if !events.isEmpty || selection.gap != nil { facts.events[name] = events }
        // The current record may already reflect a check beyond the cutoff.
        // Keep an otherwise unrecorded hold, but never assign it a start time.
        let undated = held == nil ? selection.gap : nil
        if let reason = visibleHold ?? undated {
            let missing = visibleHold == nil ? " Detection time unknown." : ""
            facts.next = "Refresh selection \(selection.id). \(reason.rawValue)\(missing) " + (facts.next ?? "")
        }
    }
}

extension Portfolio {
    func reportingSnapshot(
        now: () -> Date, zone: TimeZone, previous: ReportingSnapshot? = nil
    ) throws -> ReportingSnapshot {
        try database.read { db in
            try verifyOwnership(db)
            let records: Records
            do { records = try Records(db) }
            catch is DecodingError { throw DuskError.incompatible }
            guard records.history == reference.history, records.owner == OwnerID.current else { throw DuskError.incompatible }
            let cutoff = now()
            if let previous {
                guard previous.history == records.history else { throw DuskError.wrongHistory }
                guard previous.revision <= records.revision, previous.report.cutoff <= cutoff
                else { throw DuskError.stale }
            }
            let inventory = try AdmissionInventory(db, records: records)
            let view = try Inspection(records, id: nil, time: Int64(cutoff.timeIntervalSince1970))
            var observations = try inventory.observations(for: view.reviews)
            var histories: [UUID: SelectionHistory] = [:]
            for review in view.reviews {
                histories[review.selection.id] = SelectionHistory(review)
            }

            let selections = Dictionary(uniqueKeysWithValues: records.selections.map { ($0.id, $0) })
            guard let initialization = try String.fetchOne(db, sql: """
                SELECT initialization FROM portfolio WHERE singleton=1
                AND NOT EXISTS (SELECT 1 FROM evidence WHERE revision <= 1 OR revision > portfolio.revision)
                """) else { throw DuskError.incompatible }
            var sequence = ReceiptSequence(portfolio: reference, records: records, selections: selections,
                                           initialization: initialization)
            let receipts = try Row.fetchCursor(db, sql: """
                SELECT r.revision, r.caller, r.request, r.normalized, r.reply, e.body FROM receipts r
                LEFT JOIN evidence e ON r.revision = e.revision ORDER BY r.revision
                """)
            var evidence: [ReportingSnapshot.Reference] = []
            while let row = try receipts.next() {
                guard let receipt = try sequence.read(row) else { continue }
                let ref = receipt.reference
                // Check the original task before routing by selection. Otherwise a
                // pending peer can hide a damaged admission when the Owner repeats it.
                if let task = ref.task, let origin = inventory.selectionByTask[task], ref.selection != origin {
                    throw DuskError.incompatible
                }
                evidence.append(ref)
                // An omitted peer has no event or time to add to the report.
                for key in receipt.uncertainPeers { histories[key]?.questionRecovery() }
                for key in ref.rechecked + [ref.selection].compactMap({ $0 }) {
                    guard selections[key] != nil else { throw DuskError.incompatible }
                    try histories[key]?.observe(receipt, through: cutoff)
                }
            }
            guard Set(sequence.selected.keys) == Set(selections.keys),
                  sequence.revision == records.revision, sequence.settings == records.settingsRevision,
                  sequence.authority == records.authorityRevision, sequence.paused == records.paused
            else { throw DuskError.incompatible }
            for (id, bound) in sequence.revisions {
                guard let choice = selections[id] else { throw DuskError.incompatible }
                try bound.validateRevision(choice.revision)
            }
            // Each first use already matched its operation and time. Check
            // the totals by grant to catch stray charges, including repeats.
            let uses = Dictionary(grouping: records.uses, by: \.grant)
            for grant in records.grants {
                let count: Int
                switch grant.scope {
                case .selection:
                    guard sequence.selectionGrants[grant.id] != nil else { throw DuskError.incompatible }
                    count = sequence.selectionUses[grant.id, default: []].count
                case .admission(let scope):
                    guard sequence.admissionGrants[grant.id] == scope.selection else { throw DuskError.incompatible }
                    count = sequence.admissions[scope.selection]?.grant == grant.id ? 1 : 0
                case .assignment: continue
                }
                guard (uses[grant.id]?.count ?? 0) == count,
                      grant.revokedAt == nil || sequence.revoked[grant.id] != nil
                else { throw DuskError.incompatible }
            }
            for history in histories.values {
                let id = ReportProjection.TaskID(project: history.selection.project, task: history.task.id)
                guard var facts = observations[id] else { throw DuskError.incompatible }
                try history.apply(to: &facts)
                observations[id] = facts
            }

            // Only surviving reviews supply facts. A missing review keeps its
            // confirmed identity and gets the projection's Unverified row.
            var admitted = inventory.coverage
            admitted.tasks.formUnion(sequence.admissions.values.map(\.id))
            let pending = view.pending.map { note in
                guard sequence.admissions[note.selection.id] != nil else { return note }
                return Inspection.Coverage(selection: note.selection, reason: "The admitted review is missing.",
                                           next: "Reconcile the task with its admission receipt.")
            }
            let prior = previous?.coverage ?? .init()
            let expected = ReportProjection.Coverage(
                projects: admitted.projects.union(prior.projects), tasks: admitted.tasks.union(prior.tasks))
            let report = ReportProjection(
                cutoff: cutoff, zone: zone, admitted: admitted, prior: prior, observations: observations)
            try expected.validate(projects: report.projects, tasks: report.rows.map(\.id))
            return ReportingSnapshot(
                history: records.history, revision: records.revision, dispatchPaused: records.paused,
                reviews: view.reviews, pending: pending, evidence: evidence, coverage: expected, report: report)
        }
    }
}
