module cydo.domain.tasks.history_operations;

enum HistoryOperation { fork, undo }
/// Whether the task's agent session is live and, if so, ready for an
/// in-process history operation (no turn running or queued, and the agent
/// supports the operation).
enum NativeSessionState { dead, liveReady, liveBusy, liveSubtreeBusy }
