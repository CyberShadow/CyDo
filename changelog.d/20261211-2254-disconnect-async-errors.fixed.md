Fix a server crash when an asynchronous error arrives after a browser disconnects

CyDo discards late errors from un-sending a message, moving a tool call to the background, or archiving a task if the browser that requested the operation has already disconnected.
