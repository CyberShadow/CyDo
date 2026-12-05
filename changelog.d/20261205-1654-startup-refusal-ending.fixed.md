Handle agent startup refusals as startup failures

When an agent refuses to start and its process exits before CyDo reads the refusal, CyDo now uses the startup failure to decide how to handle queued work and pending cancellation.
