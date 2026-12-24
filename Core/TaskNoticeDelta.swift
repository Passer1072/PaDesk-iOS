import Foundation

/// Changes only; the first account snapshot must not replay old notifications.
struct TaskNoticeDelta {
    let decision, result: Bool
    var empty: Bool { !decision && !result }

    init(previous:PetiteWorkspace?, inbox:PetiteWorkspace.Inbox?, current:PetiteWorkspace, feed:PetiteWorkspace.Inbox) {
        guard let previous, let inbox else { decision = false; result = false; return }
        let old = Dictionary(previous.tasks.map { ($0.id,$0) },uniquingKeysWith:{ _,new in new })
        let seen = Dictionary(inbox.items.map { ($0.id,$0.decision_id) },uniquingKeysWith:{ _,new in new })
        let updates = current.tasks.filter { task in
            guard let prior = old[task.id] else { return task.pending }
            return prior.status != task.status || prior.question_id != task.question_id
        }
        decision = updates.contains { $0.pending } || feed.items.contains {
            !$0.decision_id.isEmpty && seen[$0.id] != $0.decision_id
        }
        result = updates.contains { $0.finished } || feed.items.contains {
            $0.decision_id.isEmpty && seen[$0.id] == nil
        }
    }
}
