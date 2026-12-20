A provider error at the start of a Copilot turn no longer stops the CyDo server

When the model API rejected a Copilot request before any reply, the CyDo backend stopped on an internal assertion. The turn now ends showing the provider's error, and the task accepts the next message.
