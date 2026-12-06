Tasks with a removed agent report an error without stopping CyDo

If a config reload removes a task's agent, CyDo reports the missing agent on the task when it cannot prepare a message, steer a live session, authorize a tool call, copy session history, or generate suggestions. A rejected send leaves an already-running task active. For a draft that has never started, select a configured agent to retry the first message.
