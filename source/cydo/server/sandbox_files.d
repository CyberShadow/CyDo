module cydo.server.sandbox_files;

import ae.utils.promise : Promise;
import cydo.agent.resolver : TaskAgentUnavailable;
import cydo.protocol : GitCommitSubjectsRequest;
import cydo.web.transport : ContentFileReady, ContentFileResult, SandboxReadReady,
	SandboxReadResult, SandboxReadStatus, SandboxWriteReady, SandboxWriteResult, SandboxWriteStatus;
import cydo.workflow.git_view : GitCommitQuery, GitCommitFileQuery, readGitCommit,
	readGitCommitFile, readGitCommitSubjects;
import cydo.workflow.show : writeShownFile, ShownFileWriteResult, ShownFileWriteStatus;
import cydo.workflow.sessions.task_runner : SandboxedCommandResult;

final class SandboxFiles
{
	private Promise!SandboxedCommandResult delegate(int, string[], immutable(ubyte)[]) runInTaskSandbox;
	private string delegate(int) unavailableShownTaskReason;
	private void delegate(int, string, string) reportUnavailableTaskAgent;
	private bool delegate(int) taskExists;

	this(Promise!SandboxedCommandResult delegate(int, string[], immutable(ubyte)[]) runInTaskSandbox,
		string delegate(int) unavailableShownTaskReason,
		void delegate(int, string, string) reportUnavailableTaskAgent, bool delegate(int) taskExists)
	{
		this.runInTaskSandbox = runInTaskSandbox;
		this.unavailableShownTaskReason = unavailableShownTaskReason;
		this.reportUnavailableTaskAgent = reportUnavailableTaskAgent;
		this.taskExists = taskExists;
	}

	private Promise!SandboxedCommandResult runRead(int tid, string[] command)
	{
		return runInTaskSandbox(tid, command, null);
	}

	void writeLiveFile(int tid, string path, string ifMatch, immutable(ubyte)[] bytes, SandboxWriteReady ready)
	{
		auto reason = unavailableShownTaskReason(tid);
		if (reason.length)
		{
			ready(SandboxWriteResult(taskExists(tid) ? SandboxWriteStatus.unavailable : SandboxWriteStatus.taskNotFound,
				reason: reason));
			return;
		}

		void unavailable(Exception e)
		{
			if (cast(TaskAgentUnavailable) e)
				reportUnavailableTaskAgent(tid, "Sandbox write unavailable", e.msg);
			ready(SandboxWriteResult(SandboxWriteStatus.unavailable, reason: e.msg));
		}

		Promise!ShownFileWriteResult write;
		try
			write = writeShownFile(runInTaskSandbox, tid, path, ifMatch, bytes);
		catch (Exception e)
		{
			unavailable(e);
			return;
		}
		write.then((ShownFileWriteResult result) {
			final switch (result.status)
			{
			case ShownFileWriteStatus.ok:
				ready(SandboxWriteResult(SandboxWriteStatus.ok, etag: result.etag));
				break;
			case ShownFileWriteStatus.preconditionFailed:
				ready(SandboxWriteResult(SandboxWriteStatus.preconditionFailed));
				break;
			case ShownFileWriteStatus.error:
				ready(SandboxWriteResult(SandboxWriteStatus.unavailable, reason: result.reason));
				break;
			}
		}, &unavailable).ignoreResult();
	}

	void lookupContentFile(int tid, string root, string relative, ContentFileReady ready)
	{
		import cydo.workflow.show : readContentFileInSandbox;

		auto reason = unavailableShownTaskReason(tid);
		if (reason.length)
		{
			ready(ContentFileResult(reason: reason));
			return;
		}

		void unavailable(Exception e)
		{
			if (cast(TaskAgentUnavailable) e)
				reportUnavailableTaskAgent(tid, "Sandbox read unavailable", e.msg);
			ready(ContentFileResult(reason: e.msg));
		}
		Promise!(immutable(ubyte)[]) read;
		try
			read = readContentFileInSandbox(&runRead, tid, root, relative);
		catch (Exception e)
		{
			unavailable(e);
			return;
		}
		read.then((immutable(ubyte)[] bytes) {
			ready(ContentFileResult(true, bytes));
		}, &unavailable).ignoreResult();
	}

	void lookupLiveFile(int tid, string path, SandboxReadReady ready)
	{
		import cydo.workflow.show : readShownFile, ShownFile;

		readInSandbox(tid, () => readShownFile(&runRead, tid, path)
			.then((ShownFile file) => SandboxReadResult(SandboxReadStatus.ok, file.mediaType, file.bytes, etag: file.etag)), ready);
	}

	void lookupGitCommit(int tid, GitCommitQuery query, SandboxReadReady ready)
	{
		readInSandbox(tid, () => readGitCommit(&runRead, tid, query)
			.then((immutable(ubyte)[] bytes) => SandboxReadResult(SandboxReadStatus.ok, "application/json", bytes)),
			ready);
	}

	void lookupGitCommitFile(int tid, GitCommitFileQuery query, SandboxReadReady ready)
	{
		readInSandbox(tid, () => readGitCommitFile(&runRead, tid, query)
			.then((immutable(ubyte)[] bytes) => SandboxReadResult(SandboxReadStatus.ok, "application/json", bytes)),
			ready);
	}

	void lookupGitCommitSubjects(int tid, GitCommitSubjectsRequest request, SandboxReadReady ready)
	{
		readInSandbox(tid, () => readGitCommitSubjects(&runRead, tid, request)
			.then((immutable(ubyte)[] bytes) => SandboxReadResult(SandboxReadStatus.ok, "application/json", bytes)),
			ready);
	}

	private void readInSandbox(int tid, Promise!SandboxReadResult delegate() start, SandboxReadReady ready)
	{
		import cydo.workflow.show : ShownFileNotFound;
		auto reason = unavailableShownTaskReason(tid);
		if (reason.length)
		{
			ready(SandboxReadResult(status: taskExists(tid) ? SandboxReadStatus.unavailable : SandboxReadStatus.taskNotFound,
				reason: reason));
			return;
		}
		void unavailable(Exception e)
		{
			if (cast(TaskAgentUnavailable) e)
				reportUnavailableTaskAgent(tid, "Sandbox read unavailable", e.msg);
			ready(SandboxReadResult(cast(ShownFileNotFound) e ? SandboxReadStatus.fileNotFound : SandboxReadStatus.unavailable, reason: e.msg));
		}
		Promise!SandboxReadResult read;
		try
			read = start();
		catch (Exception e)
		{
			unavailable(e);
			return;
		}
		read.then(ready, &unavailable).ignoreResult();
	}
}
