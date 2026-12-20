module cydo.server.sandbox_files;

import ae.utils.promise : Promise;
import cydo.agent.resolver : TaskAgentUnavailable;
import cydo.protocol : GitCommitSubjectsRequest;
import cydo.web.transport : ContentFileReady, ContentFileResult, SandboxReadReady,
	SandboxReadResult, SandboxReadStatus;
import cydo.workflow.git_view : GitCommitQuery, GitCommitFileQuery, readGitCommit,
	readGitCommitFile, readGitCommitSubjects;
import cydo.workflow.sessions.task_runner : SandboxedCommandResult;

final class SandboxFiles
{
	private Promise!SandboxedCommandResult delegate(int, string[]) runInTaskSandbox;
	private string delegate(int) unavailableShownTaskReason;
	private void delegate(int, string, string) reportUnavailableTaskAgent;
	private bool delegate(int) taskExists;

	this(Promise!SandboxedCommandResult delegate(int, string[]) runInTaskSandbox,
		string delegate(int) unavailableShownTaskReason,
		void delegate(int, string, string) reportUnavailableTaskAgent, bool delegate(int) taskExists)
	{
		this.runInTaskSandbox = runInTaskSandbox;
		this.unavailableShownTaskReason = unavailableShownTaskReason;
		this.reportUnavailableTaskAgent = reportUnavailableTaskAgent;
		this.taskExists = taskExists;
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
			read = readContentFileInSandbox(runInTaskSandbox, tid, root, relative);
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

		readInSandbox(tid, () => readShownFile(runInTaskSandbox, tid, path)
			.then((ShownFile file) => SandboxReadResult(SandboxReadStatus.ok, file.mediaType, file.bytes, etag: file.etag)), ready);
	}

	void lookupGitCommit(int tid, GitCommitQuery query, SandboxReadReady ready)
	{
		readInSandbox(tid, () => readGitCommit(runInTaskSandbox, tid, query)
			.then((immutable(ubyte)[] bytes) => SandboxReadResult(SandboxReadStatus.ok, "application/json", bytes)),
			ready);
	}

	void lookupGitCommitFile(int tid, GitCommitFileQuery query, SandboxReadReady ready)
	{
		readInSandbox(tid, () => readGitCommitFile(runInTaskSandbox, tid, query)
			.then((immutable(ubyte)[] bytes) => SandboxReadResult(SandboxReadStatus.ok, "application/json", bytes)),
			ready);
	}

	void lookupGitCommitSubjects(int tid, GitCommitSubjectsRequest request, SandboxReadReady ready)
	{
		readInSandbox(tid, () => readGitCommitSubjects(runInTaskSandbox, tid, request)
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
