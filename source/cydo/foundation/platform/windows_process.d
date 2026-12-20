module cydo.foundation.platform.windows_process;

version (Windows):

import core.sys.windows.windows;
import std.process : Config;
import cydo.foundation.platform.process : compareEnvironmentKeys, mergeProcessEnvironment, nativeProcessEnvironment,
	processEnvironmentKey, ProcessSpec, ProcessStream, setProcessEnvironment;

private enum defaultPathExt = ".COM;.EXE;.BAT;.CMD";

string resolveExecutablePath(string executable, const string[string] env)
{
	string unavailableReason;
	return resolveExecutablePath(executable, env, unavailableReason);
}

string resolveExecutablePath(string executable, const string[string] env, out string unavailableReason)
{
	if (!executable.length)
		return null;

	auto effective = inheritedWindowsEnvironment();
	mergeProcessEnvironment(effective, env);
	auto selected = findExecutable(executable, effective, unavailableReason);
	if (unavailableReason.length)
		return null;
	unavailableReason = batchScriptReason(selected);
	return unavailableReason.length ? null : selected;
}

string resolveExecutablePath(string executable, ref const ProcessSpec launch)
{
	import std.exception : enforce;

	if (!executable.length)
		return null;

	string reason;
	auto selected = findExecutable(executable, windowsProcessEnvironment(launch), reason, launch.cwd);
	enforce(!reason.length, reason);
	reason = batchScriptReason(selected);
	enforce(!reason.length, reason);
	return selected;
}

private bool isBatchScript(string path)
{
	import std.path : extension;
	import std.uni : icmp;

	auto suffix = extension(path);
	return icmp(suffix, ".bat") == 0 || icmp(suffix, ".cmd") == 0;
}

private string batchScriptReason(string path)
{
	if (isBatchScript(path))
		return "Batch scripts are unsupported as launched executables: "
			~ path ~ "; configure a native executable instead";
	return null;
}

private string absoluteWindowsPath(string path)
{
	import ae.sys.windows.exception : wenforce;
	import std.utf : toUTF16z, toUTF8;

	auto name = path.toUTF16z;
	auto size = GetFullPathNameW(name, 0, null, null);
	(size != 0).wenforce("GetFullPathNameW");
	auto buffer = new wchar[size];
	auto length = GetFullPathNameW(name, size, buffer.ptr, null);
	(length != 0).wenforce("GetFullPathNameW");
	assert(length < size);
	return buffer[0 .. length].toUTF8;
}

private string findExecutable(string executable, const string[string] env, out string unavailableReason,
	string cwd = null)
{
	import std.algorithm : endsWith, splitter, startsWith;
	import std.path : baseName, buildPath, driveName, extension, isAbsolute, isRooted;

	auto searchPath = env.get(processEnvironmentKey(env, "PATH"), null);
	auto extensions = env.get(processEnvironmentKey(env, "PATHEXT"), defaultPathExt);

	bool isCandidate(string path, bool searchingPath)
	{
		import std.file : FileException;

		try
		{
			// Stop at an existing batch file so callers can report why it cannot launch.
			return isExecutableFile(path) || (isBatchScript(path) && isProcessFile(path));
		}
		catch (FileException e)
		{
			if (!searchingPath)
				throw e;
			return false;
		}
	}

	string findIn(string path, bool searchingPath = false)
	{
		if (extension(path).length)
			return isCandidate(path, searchingPath) ? path : null;
		foreach (suffix; extensions.splitter(';'))
			if (suffix.length && isCandidate(path ~ suffix, searchingPath))
				return path ~ suffix;
		return null;
	}
	if (isAbsolute(executable))
		return findIn(absoluteWindowsPath(executable));
	if (driveName(executable).length || isRooted(executable))
	{
		unavailableReason = "Unsupported Windows executable path: " ~ executable
			~ "; use an absolute or plain relative path";
		return null;
	}
	if (executable != baseName(executable))
		return findIn(absoluteWindowsPath(cwd.length ? buildPath(cwd, executable) : executable));

	foreach (entry; searchPath.splitter(';'))
	{
		auto directory = entry.length >= 2 && entry.startsWith('"') && entry.endsWith('"')
			? entry[1 .. $ - 1] : entry;
		if (directory.length)
			if (auto found = findIn(buildPath(absoluteWindowsPath(directory), executable), true))
				return found;
	}
	return null;
}

bool isExecutableFile(string path)
{
	import std.path : extension;
	import std.uni : icmp;

	auto suffix = extension(path);
	return (icmp(suffix, ".exe") == 0 || icmp(suffix, ".com") == 0) && isProcessFile(path);
}

private bool isProcessFile(string path)
{
	import cydo.foundation.platform.path : existingPathAttributes;

	auto attributes = existingPathAttributes(path);
	return attributes != 0 && !(attributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_DEVICE));
}

package(cydo) string[string] inheritedWindowsEnvironment() @trusted
{
	import ae.sys.windows.exception : wenforce;
	import std.algorithm : countUntil;
	import std.string : fromStringz;
	import std.utf : toUTF8;

	auto block = GetEnvironmentStringsW();
	(block !is null).wenforce("GetEnvironmentStringsW");
	scope (exit) FreeEnvironmentStringsW(block);
	string[string] values;
	for (auto entry = block; *entry;)
	{
		auto text = fromStringz(entry);
		entry += text.length + 1;
		if (text[0] == '=')
			continue; // Windows keeps drive working directories in pseudo-entries.
		auto separator = text.countUntil('=');
		assert(separator > 0);
		values[text[0 .. separator].toUTF8] = text[separator + 1 .. $].toUTF8;
	}
	return values;
}

private string[string] windowsProcessEnvironment(ref const ProcessSpec launch)
{
	import std.exception : enforce;

	auto inherited = inheritedWindowsEnvironment();
	auto systemRootKey = processEnvironmentKey(inherited, "SystemRoot");
	auto systemRoot = inherited.get(systemRootKey, null);
	enforce(systemRoot.length, "Windows process environment requires SystemRoot");
	auto values = launch.replaceEnvironment ? null : inherited;
	mergeProcessEnvironment(values, nativeProcessEnvironment(launch));
	setProcessEnvironment(values, systemRootKey, systemRoot);
	return values;
}

private wchar[] environmentBlock(const string[string] values)
{
	import std.algorithm : map, sort;
	import std.array : array;
	import std.utf : toUTF16;

	auto names = values.keys.map!(name => name.toUTF16).array;
	names.sort!((left, right) => compareEnvironmentKeys(left, right) < 0);
	wchar[] block;
	foreach (name; names)
	{
		import std.utf : toUTF8;

		block ~= name ~ '=' ~ values[name.toUTF8].toUTF16 ~ '\0';
	}
	return block ~ '\0';
}

package(cydo) void closeProcessHandle(ref HANDLE handle) nothrow
{
	if (handle)
	{
		auto closed = CloseHandle(handle);
		assert(closed);
		handle = null;
	}
}

package(cydo) struct WindowsProcess
{
	HANDLE process, job;
	int pid;

	@disable this(this);

	void close() nothrow
	{
		closeProcessHandle(job);
		closeProcessHandle(process);
	}

	void kill()
	{
		import ae.sys.windows.exception : wenforce;

		TerminateJobObject(job, 1).wenforce("TerminateJobObject");
	}
}

package(cydo) struct WindowsProcessStdio
{
	HANDLE[3] parents;
	private HANDLE[3] children;

	@disable this(this);

	void close() nothrow
	{
		closeChildren();
		foreach (ref handle; parents)
			closeProcessHandle(handle);
	}

	void closeChildren() nothrow
	{
		foreach (ref handle; children)
			closeProcessHandle(handle);
	}

	HANDLE takeParent(size_t index) nothrow
	{
		auto handle = parents[index];
		parents[index] = null;
		return handle;
	}
}

private shared ulong pipeSequence;

package(cydo) WindowsProcessStdio prepareWindowsProcessStdio(ref const ProcessSpec launch)
{
	import ae.sys.windows.exception : wenforce;
	import core.atomic : atomicOp;
	import std.format : format;
	import std.utf : toUTF16z;

	WindowsProcessStdio io;
	scope (failure) io.close();
	auto inherit = SECURITY_ATTRIBUTES(SECURITY_ATTRIBUTES.sizeof, null, TRUE);
	const streams = [launch.stdin, launch.stdout, launch.stderr];
	foreach (index, policy; streams)
	{
		const input = index == 0;
		const access = input ? GENERIC_READ : GENERIC_WRITE;
		final switch (policy)
		{
		case ProcessStream.pipe:
			auto sequence = atomicOp!"+="(pipeSequence, 1UL);
			auto name = format(r"\\.\pipe\cydo-process-%s-%s", GetCurrentProcessId(), sequence).toUTF16z;
			auto parent = CreateNamedPipeW(name,
				(input ? PIPE_ACCESS_OUTBOUND : PIPE_ACCESS_INBOUND) | FILE_FLAG_OVERLAPPED | 0x00080000,
				PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | 0x00000008, 1, 65536, 65536, 0, null);
			(parent != INVALID_HANDLE_VALUE).wenforce("CreateNamedPipeW");
			io.parents[index] = parent;
			auto child = CreateFileW(name, access, 0, &inherit, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, null);
			(child != INVALID_HANDLE_VALUE).wenforce("Open child pipe");
			io.children[index] = child;
			break;
		case ProcessStream.discard:
			auto child = CreateFileW("NUL"w.ptr, access, FILE_SHARE_READ | FILE_SHARE_WRITE,
				&inherit, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, null);
			(child != INVALID_HANDLE_VALUE).wenforce("Open NUL");
			io.children[index] = child;
			break;
		case ProcessStream.inherit:
			const ids = [STD_INPUT_HANDLE, STD_OUTPUT_HANDLE, STD_ERROR_HANDLE];
			auto handle = GetStdHandle(ids[index]);
			if (handle is null || handle == INVALID_HANDLE_VALUE)
				break;
			auto current = GetCurrentProcess();
			DuplicateHandle(current, handle, current, &io.children[index],
				0, TRUE, DUPLICATE_SAME_ACCESS).wenforce("Duplicate standard handle");
			break;
		case ProcessStream.otherOutput:
			assert(!input && streams[3 - index] != ProcessStream.otherOutput);
			break;
		}
	}
	return io;
}

// The pinned druntime headers do not declare the extended startup API.
private struct STARTUPINFOEXW
{
	STARTUPINFOW StartupInfo;
	void* lpAttributeList;
}

private enum DWORD EXTENDED_STARTUPINFO_PRESENT = 0x00080000;
private enum ULONG_PTR PROC_THREAD_ATTRIBUTE_HANDLE_LIST = 0x00020002;

private extern (Windows)
{
	BOOL InitializeProcThreadAttributeList(void*, DWORD, DWORD, size_t*);
	BOOL UpdateProcThreadAttribute(void*, DWORD, ULONG_PTR, void*, size_t, void*, size_t*);
	void DeleteProcThreadAttributeList(void*);
}

package(cydo) WindowsProcess spawnWindowsProcess(ref const ProcessSpec launch, ref WindowsProcessStdio io)
{
	import ae.sys.windows.exception : wenforce;
	import std.algorithm : canFind, map;
	import std.array : join;
	import std.exception : enforce;
	import std.process : escapeWindowsArgument;
	import std.utf : toUTF16, toUTF16z;

	assert(launch.argv.length);
	auto environment = windowsProcessEnvironment(launch);
	string reason;
	auto executable = findExecutable(launch.argv[0], environment, reason, launch.cwd);
	enforce(!reason.length, reason);
	enforce(executable.length, "Executable not found: " ~ launch.argv[0]);
	reason = batchScriptReason(executable);
	enforce(!reason.length, reason);
	auto command = (launch.argv.map!escapeWindowsArgument.join(" ").toUTF16 ~ '\0').dup;
	auto env = environmentBlock(environment);
	auto cwd = launch.cwd.length ? launch.cwd.toUTF16z : null;

	WindowsProcess child;
	scope (failure) child.close();
	child.job = CreateJobObjectW(null, null);
	(child.job !is null).wenforce("CreateJobObjectW");
	JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits;
	limits.BasicLimitInformation.LimitFlags = 0x00002000; // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
	SetInformationJobObject(child.job, JOBOBJECTINFOCLASS.JobObjectExtendedLimitInformation, &limits, limits.sizeof)
		.wenforce("SetInformationJobObject");

	STARTUPINFOEXW startup;
	startup.StartupInfo.cb = startup.sizeof;
	startup.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
	startup.StartupInfo.hStdInput = io.children[0];
	startup.StartupInfo.hStdOutput = launch.stdout == ProcessStream.otherOutput ? io.children[2] : io.children[1];
	startup.StartupInfo.hStdError = launch.stderr == ProcessStream.otherOutput ? io.children[1] : io.children[2];

	HANDLE[3] inherited;
	size_t handleCount;
	foreach (handle; [startup.StartupInfo.hStdInput, startup.StartupInfo.hStdOutput, startup.StartupInfo.hStdError])
		if (handle && !inherited[0 .. handleCount].canFind(handle))
			inherited[handleCount++] = handle;

	DWORD flags = CREATE_SUSPENDED | CREATE_UNICODE_ENVIRONMENT | CREATE_NO_WINDOW;
	scope (exit)
		if (startup.lpAttributeList)
			DeleteProcThreadAttributeList(startup.lpAttributeList);
	if (handleCount)
	{
		size_t attributeBytes;
		InitializeProcThreadAttributeList(null, 1, 0, &attributeBytes);
		auto attributes = new ubyte[attributeBytes];
		InitializeProcThreadAttributeList(attributes.ptr, 1, 0, &attributeBytes)
			.wenforce("InitializeProcThreadAttributeList");
		startup.lpAttributeList = attributes.ptr;
		UpdateProcThreadAttribute(startup.lpAttributeList, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
			inherited.ptr, handleCount * HANDLE.sizeof, null, null).wenforce("Set child handle list");
		flags |= EXTENDED_STARTUPINFO_PRESENT;
	}
	else
		startup.StartupInfo.cb = STARTUPINFOW.sizeof;

	PROCESS_INFORMATION info;
	CreateProcessW(executable.toUTF16z, command.ptr, null, null, handleCount != 0, flags,
		env.ptr, cwd, &startup.StartupInfo, &info).wenforce("CreateProcessW");
	child.process = info.hProcess;
	child.pid = cast(int) info.dwProcessId;
	scope (exit) closeProcessHandle(info.hThread);
	if (!AssignProcessToJobObject(child.job, child.process))
	{
		auto error = GetLastError();
		auto terminated = TerminateProcess(child.process, 1);
		assert(terminated);
		SetLastError(error);
		false.wenforce("AssignProcessToJobObject");
	}
	(ResumeThread(info.hThread) != DWORD.max).wenforce("ResumeThread");
	io.closeChildren();
	return child;
}

package(cydo) string describeOsProcess(int pid)
{
	return "Windows process";
}

auto executeDetached(scope const(char[])[] args, const string[string] env = null,
	Config config = Config.none, size_t maxOutput = size_t.max,
	scope const(char)[] workDir = null) @trusted
{
	import std.typecons : tuple;

	auto launch = captureSpec(args, env, config, workDir, ProcessStream.otherOutput);
	auto result = capture(launch, maxOutput);
	return tuple!("status", "output")(result.status, result.output);
}

auto executeDetached(ref ProcessSpec launch, Config config = Config.none) @trusted
{
	import std.typecons : tuple;

	assert(config == Config.none);
	assert(launch.stdin == ProcessStream.inherit && launch.stdout == ProcessStream.pipe
		&& launch.stderr == ProcessStream.otherOutput);
	auto result = capture(launch, size_t.max);
	return tuple!("status", "output")(result.status, result.output);
}

auto executeDetachedSeparateStderr(scope const(char[])[] args, const string[string] env = null)
{
	auto launch = captureSpec(args, env, Config.none, null, ProcessStream.pipe);
	return capture(launch, size_t.max);
}

private ProcessSpec captureSpec(scope const(char[])[] args, const string[string] env,
	Config config, scope const(char)[] workDir, ProcessStream stderr)
{
	import std.algorithm : map;
	import std.array : array;

	assert(config == Config.none || config == Config.newEnv);
	string[string] overrides;
	foreach (name, value; env)
		overrides[name] = value;
	return ProcessSpec(args.map!(arg => arg.idup).array, overrides, workDir.idup,
		replaceEnvironment: config == Config.newEnv, stdout: ProcessStream.pipe, stderr: stderr);
}

private auto capture(ref const ProcessSpec launch, size_t maxOutput)
{
	import ae.sys.windows.exception : wenforce;
	import std.algorithm : min;
	import std.array : Appender;
	import std.typecons : tuple;

	auto io = prepareWindowsProcessStdio(launch);
	scope (exit) io.close();
	auto child = spawnWindowsProcess(launch, io);
	scope (exit) child.close();

	struct CaptureStream
	{
		HANDLE pipe;
		OVERLAPPED read;
		char[4096] buffer;
		Appender!string text;

		void submit()
		{
			if (ReadFile(pipe, buffer.ptr, buffer.length, null, &read))
				return;
			auto error = GetLastError();
			if (error == ERROR_BROKEN_PIPE)
				pipe = null;
			else
				(error == ERROR_IO_PENDING).wenforce("Read process output");
		}
	}

	CaptureStream[2] streams;
	scope (exit)
		foreach (ref stream; streams)
		{
			if (stream.pipe)
			{
				CancelIoEx(stream.pipe, &stream.read);
				DWORD ignored;
				GetOverlappedResult(stream.pipe, &stream.read, &ignored, TRUE);
			}
			closeProcessHandle(stream.read.hEvent);
		}
	foreach (index, ref stream; streams)
	{
		stream.pipe = io.parents[index + 1];
		if (!stream.pipe)
			continue;
		stream.read.hEvent = CreateEventW(null, TRUE, FALSE, null);
		(stream.read.hEvent !is null).wenforce("Create process read event");
		stream.submit();
	}
	for (;;)
	{
		HANDLE[2] events;
		size_t[2] indices;
		uint count;
		foreach (index, ref stream; streams)
			if (stream.pipe)
			{
				events[count] = stream.read.hEvent;
				indices[count++] = index;
			}
		if (!count)
			break;
		auto ready = WaitForMultipleObjects(count, events.ptr, FALSE, INFINITE) - WAIT_OBJECT_0;
		(ready < count).wenforce("Wait for process output");
		auto stream = &streams[indices[ready]];
		DWORD bytes;
		if (!GetOverlappedResult(stream.pipe, &stream.read, &bytes, FALSE))
		{
			(GetLastError() == ERROR_BROKEN_PIPE).wenforce("Collect process output");
			stream.pipe = null;
			continue;
		}
		const remaining = maxOutput - stream.text.data.length;
		stream.text.put(stream.buffer[0 .. min(bytes, remaining)]);
		stream.submit();
	}
	(WaitForSingleObject(child.process, INFINITE) == WAIT_OBJECT_0).wenforce("Wait for child exit");
	DWORD status;
	GetExitCodeProcess(child.process, &status).wenforce("GetExitCodeProcess");
	return tuple!("status", "output", "errors")(
		cast(int) status, streams[0].text.data, streams[1].text.data);
}
