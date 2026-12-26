import SwiftUI
import UIKit

protocol InboxSwipeFeedback: Sendable {
    @MainActor func impact(_ style: UIImpactFeedbackGenerator.FeedbackStyle)
}

struct UIKitInboxSwipeFeedback: InboxSwipeFeedback {
    @MainActor func impact(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        UIImpactFeedbackGenerator(style: style).impactOccurred()
    }
}

extension EnvironmentValues {
    @Entry var inboxSwipeFeedback: any InboxSwipeFeedback = UIKitInboxSwipeFeedback()
}

#if DEBUG
@MainActor @Observable
final class RecordingInboxSwipeFeedback: InboxSwipeFeedback {
    private(set) var requests: [UIImpactFeedbackGenerator.FeedbackStyle] = []

    func impact(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        requests.append(style)
    }
}
#endif
