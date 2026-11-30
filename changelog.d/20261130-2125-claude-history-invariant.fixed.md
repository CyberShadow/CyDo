An unexpected Claude session file no longer stops the CyDo backend

The affected task shows “Failed to load session history” with the failing line and field when available. Live history updates, including pending sends, context, and fork and undo boundaries, pause for the affected task until history reloads. A fork or undo against invalid history reports the error to the requester.
