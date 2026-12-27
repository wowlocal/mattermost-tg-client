import Foundation

// The Hub's relevance seam (docs/relay-nav-activity-hub.md §5.2) backed by the engine. Not wired yet (P4): set
// `RelayWidgetRelevanceProviders.provider = RelevanceHubProvider(engine:)` and post
// `RelayWidgetRelevanceProviders.didChange` from `engine.onChange`.
extension RelevanceHubProvider: RelayWidgetRelevance {
    public func relevance(of subject: RelayWidgetRelevanceSubject, now: Date) -> RelayWidgetRelevanceVerdict {
        let answer = self.answer(id: subject.id, bot: subject.bot, relevance: subject.relevance, now: now)
        return RelayWidgetRelevanceVerdict(visible: answer.visible, score: answer.score, recheckAt: answer.recheckAt, reason: answer.reason)
    }
}
