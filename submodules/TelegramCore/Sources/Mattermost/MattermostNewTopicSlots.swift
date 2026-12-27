import Foundation

// MATTERMOST: bot topics (docs/relay-bot-topics.md). A Mattermost thread starts with a post, so the first message sent
// from a bot forum's "New Chat" is posted as a new top-level post and becomes the topic; the messages sent from "New
// Chat" while it is on its way wait for it and go out as replies in that topic. One slot per chat holds that root.
// Pure (no Postbox): `PendingMessageManager` drives it on its queue; `MattermostNewTopicSlotsTests` (host test) pins it.
struct MattermostNewTopicSlots<MessageKey: Hashable, ChatKey: Hashable> {
    struct Slot: Equatable {
        var root: MessageKey
        var groupingKey: Int64?
        /// The root's post is on the server: the slot only waits for its waiting messages to move into the topic.
        var delivered: Bool
    }

    enum Role: Equatable {
        /// This message is posted as the new topic's root.
        case root
        /// Part of the root's album: one post with it.
        case rootPart
        /// Waits for the root and goes out as a reply in its topic.
        case waiting
    }

    private(set) var slots: [ChatKey: Slot] = [:]

    init() {
    }

    func slot(_ chat: ChatKey) -> Slot? {
        return self.slots[chat]
    }

    /// A message aimed at "New Thread" begins sending. A free slot makes it the root.
    mutating func begin(chat: ChatKey, message: MessageKey, groupingKey: Int64?) -> Role {
        if let slot = self.slots[chat] {
            if slot.root == message {
                // A retry of the root itself (it never waits for itself).
                return .root
            }
            if !slot.delivered, let key = slot.groupingKey, key == groupingKey {
                return .rootPart
            }
            return .waiting
        }
        self.slots[chat] = Slot(root: message, groupingKey: groupingKey, delivered: false)
        return .root
    }

    /// The root's post was confirmed. True when this root holds the chat's slot (the caller moves the waiting
    /// messages); from now on a removal of the root (its Local → Cloud rewrite) frees nothing.
    mutating func delivered(chat: ChatKey, roots: [MessageKey]) -> Bool {
        guard var slot = self.slots[chat], roots.contains(slot.root) else {
            return false
        }
        slot.delivered = true
        self.slots[chat] = slot
        return true
    }

    /// The waiting messages moved into the topic: the slot is free again, if it still holds this root.
    mutating func finished(chat: ChatKey, root: MessageKey) {
        if self.slots[chat]?.root == root {
            self.slots[chat] = nil
        }
    }

    /// The root's send failed. True when it held the slot (the caller fails its waiting messages).
    mutating func failed(chat: ChatKey, roots: [MessageKey]) -> Bool {
        guard let slot = self.slots[chat], roots.contains(slot.root), !slot.delivered else {
            return false
        }
        self.slots[chat] = nil
        return true
    }

    /// The root left the pending messages without being delivered (deleted, cancelled). True when the slot was freed
    /// (the caller lets the oldest waiting message become the root).
    mutating func rootGone(chat: ChatKey, root: MessageKey) -> Bool {
        guard let slot = self.slots[chat], slot.root == root, !slot.delivered else {
            return false
        }
        self.slots[chat] = nil
        return true
    }
}
