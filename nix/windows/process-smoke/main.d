module cydo.process_smoke;

import ae.net.asockets : LineBufferedAdapter, WindowsPipeConnection, WindowsProcessExitWaiter, socketManager;
import ae.sys.data : Data;
import ae.utils.array : asBytes;
import core.sys.windows.windows : CloseHandle, CreatePipe, ERROR_BROKEN_PIPE, GetFileType, GetLastError,
	GetEnvironmentVariableW, GetStdHandle, HANDLE, INFINITE, OpenProcess, PeekNamedPipe,
	SECURITY_ATTRIBUTES, SetEnvironmentVariableW, SetStdHandle,
	STD_INPUT_HANDLE, TRUE,
	PROCESS_TERMINATE, Sleep, SYNCHRONIZE, TerminateProcess, WAIT_OBJECT_0,
	WAIT_TIMEOUT, WaitForSingleObject;
import cydo.foundation.host_process : executeDetached, executeDetachedSeparateStderr;
import cydo.foundation.process : closeProcessHandle, EnvironmentEntry, isExecutableFile,
	mergeProcessEnvironment, prepareWindowsProcessStdio, processEnvironmentSnapshot, ProcessSpec, ProcessStream,
	resolveExecutablePath, spawnWindowsProcess,
	WindowsProcess;
import std.conv : to;
import std.exception : collectException, enforce;
import std.file : copy, getcwd, mkdir, thisExePath, write;
import std.path : absolutePath, buildNormalizedPath, buildPath, dirName;
import std.process : environment, spawnProcess, wait;
import std.stdio : File, stderr, stdin, stdout, writeln;
import std.string : chomp, splitLines;
import std.algorithm : canFind, endsWith;
import std.utf : toUTF16z, toUTF8;

private struct Result
{
	string[] output, errors;
	int[] exits;
}

private Result run(ProcessSpec spec, void delegate(WindowsPipeConnection, ref WindowsProcess) start = null,
	void delegate(string, ref WindowsProcess) onOutput = null)
{
	spec.stdin = ProcessStream.pipe;
	spec.stdout = ProcessStream.pipe;
	spec.stderr = ProcessStream.pipe;
	WindowsProcess child;
	auto io = prepareWindowsProcessStdio(spec);
	scope (exit) io.close();
	auto input = new WindowsPipeConnection(io.takeParent(0));
	auto output = new LineBufferedAdapter(new WindowsPipeConnection(io.takeParent(1)), "\n");
	auto errors = new LineBufferedAdapter(new WindowsPipeConnection(io.takeParent(2)), "\n");
	Result result;
	output.handleReadData = (Data data) {
		auto line = (cast(string) data.toGC()).chomp;
		result.output ~= line;
		if (onOutput)
			onOutput(line, child);
	};
	errors.handleReadData = (Data data) { result.errors ~= (cast(string) data.toGC()).chomp; };
	auto waiter = new WindowsProcessExitWaiter;
	child = spawnWindowsProcess(spec, io);
	scope (exit) child.close();
	waiter.start(child.process, (int status) { result.exits ~= status; });
	if (start)
		start(input, child);
	else
		input.disconnect();
	socketManager.loop();
	return result;
}

private void quoting()
{
	auto args = ["two words", "a\"b", `C:\folder with spaces\`, `slashes\\"quote`, ""];
	auto result = run(ProcessSpec([thisExePath(), "print-arguments"] ~ args));
	assert(result.exits == [0]);
	assert(result.output == args, result.output.to!string);
}

private void environmentAndCwd()
{
	auto cwd = absolutePath("child working directory");
	mkdir(cwd);
	environment["CYDO_SMOKE_PARENT_ONLY"] = "parent";
	auto result = run(ProcessSpec([thisExePath(), "print-environment"],
		["CYDO_SMOKE_VALUE": "value with spaces"], cwd, replaceEnvironment: true));
	assert(result.exits == [0]);
	assert(result.output.length == 4, result.output.to!string);
	assert(result.output[0] == "value with spaces");
	assert(result.output[1] == environment["SystemRoot"]);
	assert(result.output[2] == "missing");
	assert(buildNormalizedPath(result.output[3]) == buildNormalizedPath(cwd));
}

private void environmentCase()
{
	auto result = run(ProcessSpec([thisExePath(), "print-environment"],
		["CyDo_sMoKe_VaLuE": "ordinary"], replaceEnvironment: true,
		baselineEnv: [EnvironmentEntry("cydo_smoke_value", "baseline")],
		driverEnv: [EnvironmentEntry("CYDO_SMOKE_VALUE", "from driver")]));
	assert(result.exits == [0] && result.output[0] == "from driver", result.output.to!string);

	string[string] config;
	mergeProcessEnvironment(config, ["Path": "from global"]);
	mergeProcessEnvironment(config, ["PATH": "from workspace"]);
	assert(config == ["PATH": "from workspace"]);
	auto duplicate = collectException(mergeProcessEnvironment(config, ["PATH": "one", "Path": "two"]));
	assert(duplicate && duplicate.msg.canFind("duplicate environment key")
		&& duplicate.msg.canFind("keys are case-insensitive"));
	auto spawnError = collectException(executeDetached([thisExePath(), "print-environment"],
		["PATH": "one", "Path": "two"]));
	assert(spawnError && spawnError.msg.canFind("duplicate environment key"));
}

private void handleInheritance()
{
	import ae.sys.windows.exception : wenforce;

	HANDLE reader, writer;
	auto inheritable = SECURITY_ATTRIBUTES(SECURITY_ATTRIBUTES.sizeof, null, TRUE);
	CreatePipe(&reader, &writer, &inheritable, 0).wenforce("Create unrelated pipe");
	scope (exit)
	{
		closeProcessHandle(writer);
		closeProcessHandle(reader);
	}
	auto result = run(ProcessSpec([thisExePath(), "sleep"]), (WindowsPipeConnection input, ref WindowsProcess child) {
		closeProcessHandle(writer);
		assert(WaitForSingleObject(child.process, 0) == WAIT_TIMEOUT, "Child must be alive during inheritance check");
		const open = PeekNamedPipe(reader, null, 0, null, null, null);
		assert(!open && GetLastError() == ERROR_BROKEN_PIPE, "Child inherited the unrelated pipe writer");
		input.disconnect();
		child.kill();
	});
	assert(result.exits == [1]);
}

private void pipes()
{
	auto result = run(ProcessSpec([thisExePath(), "echo-until-eof"]), (WindowsPipeConnection input, ref WindowsProcess) {
		input.send(Data("first input\nsecond input\n".asBytes));
		input.disconnect();
	});
	assert(result.exits == [0]);
	assert(result.output == ["received: first input", "received: second input", "stdin EOF"],
		result.output.to!string);
	assert(result.errors == ["stderr marker"], result.errors.to!string);
}

private void verifyCaptureHelpers()
{
	auto merged = executeDetached([thisExePath(), "capture"]);
	assert(merged.status == 37 && merged.output == "stdout marker\r\nstderr marker\r\n", merged.output);
	auto split = executeDetachedSeparateStderr([thisExePath(), "capture"]);
	assert(split.status == 37 && split.output.chomp == "stdout marker" && split.errors.chomp == "stderr marker");
}

private void nonzeroExit()
{
	auto result = run(ProcessSpec([thisExePath(), "fail"]));
	assert(result.exits == [37], result.exits.to!string);
	verifyCaptureHelpers();
}

private void noParentStdin()
{
	import ae.sys.windows.exception : wenforce;

	auto original = GetStdHandle(STD_INPUT_HANDLE);
	SetStdHandle(STD_INPUT_HANDLE, null).wenforce("Clear parent stdin");
	scope (exit) SetStdHandle(STD_INPUT_HANDLE, original).wenforce("Restore parent stdin");
	assert(GetStdHandle(STD_INPUT_HANDLE) is null, "Parent stdin must be absent");
	auto child = executeDetached([thisExePath(), "capture-without-stdin"]);
	assert(child.status == 0 && child.output.chomp.endsWith("capture helpers passed"), child.output);
	foreach (line; child.output.splitLines())
		writeln(line);
}

private void rejectBatchScripts()
{
	auto dir = absolutePath("batch search directory");
	mkdir(dir);
	auto batch = buildPath(dir, "example.cmd");
	write(batch, "@echo off\r\nexit /b 88\r\n");
	copy(thisExePath(), buildPath(dir, "example.exe"));
	auto env = ["PATH": dir, "PATHEXT": ".CMD;.EXE"];
	foreach (command; ["example", batch])
	{
		string reason;
		assert(!resolveExecutablePath(command, env, reason).length);
		assert(reason.canFind("Batch scripts are unsupported as launched executables"));
		assert(!resolveExecutablePath(command, env).length);
		auto spawnError = collectException(executeDetached([command, "fail"], env));
		assert(spawnError && spawnError.msg == reason);
	}
}

private void stopTree()
{
	HANDLE grandchild;
	scope (exit)
		if (grandchild !is null)
		{
			if (WaitForSingleObject(grandchild, 0) == WAIT_TIMEOUT)
				TerminateProcess(grandchild, 1);
			CloseHandle(grandchild);
		}

	auto result = run(ProcessSpec([thisExePath(), "spawn-grandchild"]), null,
		(string line, ref WindowsProcess child) {
		grandchild = OpenProcess(SYNCHRONIZE | PROCESS_TERMINATE, false, line.chomp.to!uint);
		enforce(grandchild !is null, "Open the grandchild process");
		enforce(WaitForSingleObject(grandchild, 0) == WAIT_TIMEOUT, "Grandchild must be alive before stop");
		child.kill();
		assert(WaitForSingleObject(grandchild, 5_000) == WAIT_OBJECT_0, "Grandchild survived the job kill");
	});
	assert(result.exits == [1], "Expected the native job exit code");
	assert(grandchild !is null, "Grandchild did not start");
}

private void pathExt()
{
	auto dir = absolutePath("executable search directory");
	mkdir(dir);
	auto program = buildPath(dir, "probe.COM");
	auto text = buildPath(dir, "probe.TXT");
	copy(thisExePath(), program);
	write(text, "not a program");
	mkdir(buildPath(dir, "directory.COM"));
	auto env = ["PATH": dir, "PATHEXT": ".COM;.EXE"];
	assert(isExecutableFile(program));
	assert(!isExecutableFile(text));
	assert(!resolveExecutablePath(text, env).length);
	assert(!resolveExecutablePath("probe", ["PATH": dir, "PATHEXT": ".TXT"]).length);
	assert(resolveExecutablePath("probe", ["PATH": dir, "PATHEXT": ".TXT;.COM"]) == program);
	assert(!isExecutableFile(buildPath(dir, "directory.COM")));
	assert(resolveExecutablePath("probe", env) == program);
	assert(resolveExecutablePath("missing", env) == "");

	auto result = run(ProcessSpec(["probe", "fail"],
		["Path": buildPath(dir, "missing"), "Pathext": ".EXE"],
		replaceEnvironment: true,
		driverEnv: [EnvironmentEntry("PATH", dir), EnvironmentEntry("PATHEXT", ".COM")]));
	assert(result.exits == [37]);
}

private string nativeEnv(string key)
{
	wchar[64] value;
	auto size = GetEnvironmentVariableW(key.toUTF16z, value.ptr, value.length);
	assert(size < value.length);
	return value[0 .. size].toUTF8;
}

private void environmentUnicode()
{
	import ae.sys.windows.exception : wenforce;

	foreach (pair; [["CYDO_ß", "CYDO_SS"], ["CYDO_ẞ", "CYDO_ß"],
		["CYDO_ﬀ", "CYDO_FF"], ["CYDO_ı", "CYDO_I"]])
	{
		auto first = pair[0];
		auto second = pair[1];
		SetEnvironmentVariableW(first.toUTF16z, "first"w.ptr).wenforce("Set first native key");
		scope (exit) SetEnvironmentVariableW(first.toUTF16z, null).wenforce("Remove first native key");
		SetEnvironmentVariableW(second.toUTF16z, "second"w.ptr).wenforce("Set second native key");
		scope (exit) SetEnvironmentVariableW(second.toUTF16z, null).wenforce("Remove second native key");

		auto command = [thisExePath(), "print-native-env", first, second];
		auto inherited = run(ProcessSpec(command));
		assert(inherited.exits == [0] && inherited.output == [nativeEnv(first), nativeEnv(second)],
			inherited.output.to!string);

		assert(nativeEnv(first) == "first" && nativeEnv(second) == "second");
		auto explicitValues = run(ProcessSpec(command, [first: "early", second: "late"], replaceEnvironment: true));
		assert(explicitValues.exits == [0] && explicitValues.output == ["early", "late"],
			explicitValues.output.to!string);
	}

	string[string] layers;
	mergeProcessEnvironment(layers, ["CYDO_MixedCase": "earlier"]);
	mergeProcessEnvironment(layers, ["cydo_MIXEDcase": "winner"]);
	assert(layers == ["cydo_MIXEDcase": "winner"]);
	auto spelling = run(ProcessSpec([thisExePath(), "print-env-spelling"], layers));
	assert(spelling.exits == [0] && spelling.output == ["cydo_MIXEDcase"], spelling.output.to!string);
}

private void executablePaths()
{
	auto cwd = absolutePath("different child cwd");
	auto childBin = buildPath(cwd, "child-bin");
	auto backendBin = absolutePath("backend-bin");
	mkdir(cwd);
	mkdir(childBin);
	mkdir(backendBin);
	foreach (dir; [childBin, backendBin])
	{
		copy(thisExePath(), buildPath(dir, "probe.exe"));
		copy(buildPath(dirName(thisExePath()), "vcruntime140.dll"), buildPath(dir, "vcruntime140.dll"));
	}

	auto explicitExe = buildPath(childBin, "probe.exe");
	auto explicitAbsolute = run(ProcessSpec([explicitExe, "fail"], ["PATHEXT": ".COM"], cwd: cwd));
	assert(explicitAbsolute.exits == [37], explicitAbsolute.exits.to!string);
	auto explicitRelative = run(ProcessSpec([r".\child-bin\probe.exe", "fail"], ["PATHEXT": ".COM"], cwd: cwd));
	assert(explicitRelative.exits == [37], explicitRelative.exits.to!string);
	auto searched = run(ProcessSpec(["probe", "print-executable"], ["PATH": "backend-bin", "PATHEXT": ".exe"], cwd: cwd));
	assert(searched.exits == [0] && searched.output == [buildPath(backendBin, "probe.exe")],
		searched.output.to!string);
}

private void driveRelativeExecutable()
{
	import std.path : driveName;

	auto cwd = absolutePath("drive-relative child cwd");
	auto bin = buildPath(cwd, "child-bin");
	mkdir(cwd);
	mkdir(bin);
	auto exe = buildPath(bin, "probe.exe");
	copy(thisExePath(), exe);
	copy(buildPath(dirName(thisExePath()), "vcruntime140.dll"), buildPath(bin, "vcruntime140.dll"));
	assert(run(ProcessSpec([exe, "fail"], cwd: cwd)).exits == [37]);

	foreach (command; [driveName(cwd) ~ r"child-bin\probe.exe", exe[driveName(exe).length .. $]])
	{
		string reason;
		assert(!resolveExecutablePath(command, null, reason).length);
		assert(reason.canFind(command) && reason.canFind("use an absolute or plain relative path"), reason);
		auto spec = ProcessSpec([command, "fail"], cwd: cwd);
		auto error = collectException(run(spec));
		assert(error && error.msg == reason, reason);
	}
}

private void driveRelativePathEntry()
{
	import ae.sys.windows.exception : wenforce;
	import core.sys.windows.windows : GetFullPathNameW;
	import std.path : driveName;

	auto backendBin = absolutePath("drive-relative backend bin");
	auto cwd = absolutePath("drive-relative different cwd");
	mkdir(backendBin);
	mkdir(cwd);
	auto expected = buildPath(backendBin, "probe.exe");
	copy(thisExePath(), expected);
	copy(buildPath(dirName(thisExePath()), "vcruntime140.dll"), buildPath(backendBin, "vcruntime140.dll"));

	auto directory = driveName(backendBin) ~ "drive-relative backend bin";
	wchar[4096] buffer;
	auto length = GetFullPathNameW(buildPath(directory, "probe.exe").toUTF16z, buffer.length, buffer.ptr, null);
	(length > 0 && length < buffer.length).wenforce("GetFullPathNameW");
	assert(buffer[0 .. length].toUTF8 == expected);

	auto env = ["PATH": "missing;\"" ~ directory ~ "\"", "PATHEXT": ".exe"];
	assert(resolveExecutablePath("probe", env) == expected);
	auto result = run(ProcessSpec(["probe", "print-executable"], env, cwd: cwd));
	assert(result.exits == [0] && result.output == [expected], result.output.to!string);
}

private void concurrentCapture()
{
	import core.thread : Thread;
	import core.time : MonoTime, seconds;
	import std.file : exists;

	auto childExe = thisExePath();
	auto ready = absolutePath("capture ready");
	auto release = absolutePath("capture release");
	Exception firstFailure;
	int firstStatus;
	string firstOutput;
	auto first = new Thread({
		firstFailure = collectException({
			auto result = executeDetached([childExe, "capture-gated", ready, release]);
			firstStatus = result.status;
			firstOutput = result.output.chomp;
		}());
	});
	first.start();
	bool firstJoined;
	scope (exit)
		if (!firstJoined)
		{
			write(release, "release");
			first.join();
		}
	auto deadline = MonoTime.currTime + 5.seconds;
	while (!exists(ready) && MonoTime.currTime < deadline)
		Sleep(10);
	assert(exists(ready), "First worker's child never reached the ready gate");

	Exception secondFailure;
	int secondStatus;
	string secondOutput;
	auto second = new Thread({
		secondFailure = collectException({
			auto result = executeDetached([childExe, "capture"]);
			secondStatus = result.status;
			secondOutput = result.output;
		}());
	});
	second.start();
	second.join();

	write(release, "release");
	first.join();
	firstJoined = true;
	assert(!firstFailure && firstStatus == 37 && firstOutput == "first capture completed");
	writeln("First capture was gated live and exited 37 after release");

	auto serialControl = new Thread({
		auto result = executeDetached([childExe, "capture"]);
		assert(result.status == 37 && result.output == "stdout marker\r\nstderr marker\r\n");
	});
	serialControl.start();
	serialControl.join();
	writeln("Same second command passed from a fresh worker after closing the first capture");
	if (secondFailure)
		writeln("Second capture while first was live failed: ", secondFailure.msg);
	assert(!secondFailure && secondStatus == 37 && secondOutput == "stdout marker\r\nstderr marker\r\n",
		"Concurrent helper captures must use independent named pipes");
}

int main(string[] args)
{
	assert(args.length >= 2);
	switch (args[1])
	{
	case "quoting": quoting(); break;
	case "environment": environmentAndCwd(); break;
	case "environment-case": environmentCase(); break;
	case "environment-unicode": environmentUnicode(); break;
	case "executable-paths": executablePaths(); break;
	case "drive-relative-executable": driveRelativeExecutable(); break;
	case "drive-relative-path-entry": driveRelativePathEntry(); break;
	case "handle-inheritance": handleInheritance(); break;
	case "pipes": pipes(); break;
	case "nonzero": nonzeroExit(); break;
	case "no-parent-stdin": noParentStdin(); break;
	case "batch-script": rejectBatchScripts(); break;
	case "stop-tree": stopTree(); break;
	case "pathext": pathExt(); break;
	case "concurrent-capture": concurrentCapture(); break;
	case "capture-gated":
		import std.file : exists;

		write(args[2], "ready");
		while (!exists(args[3]))
			Sleep(10);
		writeln("first capture completed");
		return 37;
	case "print-native-env":
		foreach (key; args[2 .. $])
			writeln(nativeEnv(key));
		break;
	case "print-env-spelling":
		foreach (key, value; processEnvironmentSnapshot())
			if (value == "winner")
				writeln(key);
		break;
	case "print-executable": writeln(thisExePath()); break;
	case "print-arguments":
		foreach (arg; args[2 .. $])
			writeln(arg);
		break;
	case "print-environment":
		writeln(environment.get("CYDO_SMOKE_VALUE", "missing"));
		writeln(environment.get("SystemRoot", "missing"));
		writeln(environment.get("CYDO_SMOKE_PARENT_ONLY", "missing"));
		writeln(getcwd());
		break;
	case "echo-until-eof":
		foreach (line; stdin.byLine())
			writeln("received: ", line.chomp);
		writeln("stdin EOF");
		stderr.writeln("stderr marker");
		break;
	case "capture-without-stdin":
		import ae.sys.windows.exception : wenforce;

		// Windows can supply its own handle when the startup handle is null.
		writeln("Windows child stdin file type before clearing: ", GetFileType(GetStdHandle(STD_INPUT_HANDLE)));
		SetStdHandle(STD_INPUT_HANDLE, null).wenforce("Clear capture child stdin");
		assert(GetStdHandle(STD_INPUT_HANDLE) is null, "Capture helpers require absent parent stdin for this test");
		verifyCaptureHelpers();
		writeln("capture helpers passed");
		break;
	case "capture":
		writeln("stdout marker");
		stdout.flush();
		stderr.writeln("stderr marker");
		return 37;
	case "fail": return 37;
	case "spawn-grandchild":
		auto readNull = File("NUL", "r");
		auto writeNull = File("NUL", "w");
		auto grandchild = spawnProcess([thisExePath(), "sleep"],
			readNull, writeNull, writeNull);
		writeln(grandchild.processID);
		stdout.flush();
		return wait(grandchild);
	case "sleep": Sleep(INFINITE); break;
	default: assert(false, "Unknown smoke case: " ~ args[1]);
	}
	return 0;
}
