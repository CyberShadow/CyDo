module cydo.workflow.write_shown_file_test;

version (unittest):

import ae.net.asockets : socketManager;
import ae.utils.promise : Promise, resolve;
import std.exception : assertThrown;
import std.typecons : Nullable;

import cydo.workflow.sessions.task_runner : SandboxedCommandResult;
import cydo.workflow.show : ShownFileWriteResult, ShownFileWriteStatus, writeShownFile;

unittest // Invalid paths cannot launch a command.
{
	auto run = delegate Promise!SandboxedCommandResult(int, string[], immutable(ubyte)[]) {
		assert(false, "Invalid paths must never reach the sandbox runner");
	};
	foreach (path; ["relative", "/tmp/first\0second"])
		assertThrown(writeShownFile(run, 1, path, null, null));
}

unittest // A sandbox command's result becomes the corresponding write outcome.
{
	enum tag = `"sha256-test-tag"`;
	immutable(ubyte)[] payload = [0x61, 0x0A];
	foreach (testCase; [
		SandboxedCommandResult(0, cast(immutable(ubyte)[]) (tag ~ "\n")),
		SandboxedCommandResult(2),
		SandboxedCommandResult(1, null, "Write failed\n"),
		SandboxedCommandResult(9, null, " \n"),
	])
	{
		auto run = delegate Promise!SandboxedCommandResult(int tid, string[] args, immutable(ubyte)[] bytes) {
			assert(tid == 17);
			assert(args[1 .. $] == ["write-shown-file", "--if-match", "sha256-test-tag", "--", "/config.yaml"]);
			assert(bytes == payload);
			return resolve(testCase);
		};
		Nullable!ShownFileWriteResult result;
		writeShownFile(run, 17, "/config.yaml", tag, payload)
			.then((ShownFileWriteResult value) { result = value; }).ignoreResult();
		socketManager.loop();
		assert(!result.isNull);
		switch (testCase.status)
		{
		case 0:
			assert(result.get == ShownFileWriteResult(ShownFileWriteStatus.ok, tag));
			break;
		case 2:
			assert(result.get == ShownFileWriteResult(ShownFileWriteStatus.preconditionFailed));
			break;
		case 1:
			assert(result.get == ShownFileWriteResult(ShownFileWriteStatus.error, reason: "Write failed"));
			break;
		default:
			assert(result.get == ShownFileWriteResult(ShownFileWriteStatus.error,
				reason: "write-shown-file exited with status 9"));
			break;
		}
	}
}
