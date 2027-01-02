/// The side of a thread's bottom bar that holds Archive and Trash, as Settings has it; More Actions takes the other.
enum ThreadActionsSide: String, CaseIterable {
    case left, right

    static let key = "thread-actions-side"
}
