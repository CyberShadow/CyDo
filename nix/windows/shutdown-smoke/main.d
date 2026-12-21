module shutdown_smoke;

import ae.net.asockets : socketManager;
import ae.sys.timing : setTimeout;
import ae.sys.windows.exception : wenforce;
import core.atomic : atomicLoad, atomicStore;
import core.sys.windows.windows;
import core.time : seconds;
import std.conv : to;
import std.file : exists, remove, write;
import std.utf : toUTF16z;

import cydo.foundation.platform.signals : ShutdownController, onShutdownRequested,
	removeShutdownConsoleHandler, shutdownSmokeEntries, shutdownSmokeAfterWake,
	shutdownSmokeWaiting, shutdownSmokeInFlight;

extern(Windows) DWORD GetConsoleProcessList(DWORD*, DWORD);

private enum DWORD controlExit = 0xC000013A;
private enum forceMarker = "force-observed";
private __gshared HANDLE afterRemoval;
private __gshared HANDLE releaseHandler, teardownStarted;
private shared bool handlerTimedOut;

private extern(Windows) BOOL observeRemovedHandler(DWORD kind) nothrow @nogc
{
	return SetEvent(afterRemoval);
}

private void parkHandler() nothrow @nogc
{
	if (WaitForSingleObject(releaseHandler, 3_000) != WAIT_OBJECT_0)
		atomicStore(handlerTimedOut, true);
}

private extern(Windows) DWORD releaseOnTeardown(void*) nothrow @nogc
{
	if (WaitForSingleObject(teardownStarted, 3_000) != WAIT_OBJECT_0)
		return 1;
	return SetEvent(releaseHandler) ? 0 : 1;
}

private void exercise(DWORD control, string scenario)
{
	// Group zero broadcasts to everyone attached, including the sender.
	DWORD[2] processes;
	assert(GetConsoleProcessList(processes.ptr, processes.length) == 1
		&& processes[0] == GetCurrentProcessId(), "Expected an isolated console");
	SetConsoleCtrlHandler(null, FALSE).wenforce("Enable Ctrl+C");

	const draining = scenario == "drain" || scenario == "drain-fallback";
	const gracefulOnly = scenario == "graceful" || draining;
	HANDLE worker;
	if (draining)
	{
		releaseHandler = CreateEventW(null, TRUE, FALSE, null);
		releaseHandler.wenforce("Create native handler gate");
		teardownStarted = CreateEventW(null, TRUE, FALSE, null);
		teardownStarted.wenforce("Create teardown start event");
		shutdownSmokeAfterWake = &parkHandler;
		if (scenario == "drain-fallback")
			shutdownSmokeWaiting = { SetEvent(teardownStarted).wenforce("Signal explicit drain"); };
		worker = CreateThread(null, 0, &releaseOnTeardown, null, 0, null);
		worker.wenforce("Start native release worker");
	}

	if (scenario == "graceful")
	{
		// Console handlers run in reverse registration order. A fresh event
		// reaches this observer once CyDo stops consuming console controls.
		afterRemoval = CreateEventW(null, FALSE, FALSE, null);
		afterRemoval.wenforce("Create teardown observation event");
		SetConsoleCtrlHandler(&observeRemovedHandler, TRUE).wenforce("Install teardown observer");
	}

	const loopThread = GetCurrentThreadId();
	string[] transitions;
	auto deadline = setTimeout({ assert(false, "Console shutdown timed out"); }, 5.seconds);
	auto shutdown = new ShutdownController({
		assert(GetCurrentThreadId() == loopThread);
		transitions ~= "graceful";
		if (gracefulOnly)
			deadline.cancel();
		else
			GenerateConsoleCtrlEvent(control, 0).wenforce("Send second control during graceful shutdown");
	}, {
		assert(GetCurrentThreadId() == loopThread);
		transitions ~= "force";
		if (scenario == "default")
		{
			assert(transitions == ["graceful", "force"]);
			write(forceMarker, "");
			GenerateConsoleCtrlEvent(control, 0).wenforce("Send third control after force");
		}
		else
			deadline.cancel();
	});

	onShutdownRequested(shutdown);
	GenerateConsoleCtrlEvent(control, 0).wenforce("Send first control");
	socketManager.loop();
	assert(transitions == (gracefulOnly ? ["graceful"] : ["graceful", "force"]));
	assert(scenario != "default", "Expected the default handler to terminate the process");

	if (draining)
	{
		assert(shutdownSmokeInFlight() == 1, "Teardown missed the parked callback");
		if (scenario == "drain")
			SetEvent(teardownStarted).wenforce("Signal start of native removal");
	}
	removeShutdownConsoleHandler();
	if (draining)
	{
		assert(shutdownSmokeInFlight() == 0, "Teardown returned with the callback still in flight");
		assert(WaitForSingleObject(worker, 4_000) == WAIT_OBJECT_0, "Release worker timed out");
		DWORD code;
		GetExitCodeThread(worker, &code).wenforce("Read release worker result");
		assert(code == 0 && !atomicLoad(handlerTimedOut), "Callback did not receive the release");
		if (scenario == "drain-fallback")
		{
			shutdownSmokeWaiting = null;
			removeShutdownConsoleHandler();
		}
		CloseHandle(worker);
		CloseHandle(teardownStarted);
		CloseHandle(releaseHandler);
	}
	if (scenario == "graceful")
	{
		GenerateConsoleCtrlEvent(control, 0).wenforce("Send control after removal");
		assert(WaitForSingleObject(afterRemoval, 5_000) == WAIT_OBJECT_0,
			"Control did not reach the observer after teardown");
		assert(atomicLoad(shutdownSmokeEntries) == 1, "The removed handler still received the second event");
		SetConsoleCtrlHandler(&observeRemovedHandler, FALSE).wenforce("Remove teardown observer");
		// Keep the event valid until process exit, including while its handler returns.
	}
}

private void launch(string exe, string control, string scenario)
{
	// The driver keeps the builder's console. Only the child receives the
	// broadcasts, while its inherited stdout and stderr stay in the build log.
	assert(!exists(forceMarker));
	scope (exit) if (exists(forceMarker)) remove(forceMarker);

	auto command = ('"' ~ exe ~ "\" child " ~ control ~ " " ~ scenario).toUTF16z;
	STARTUPINFOW startup;
	startup.cb = STARTUPINFOW.sizeof;
	startup.dwFlags = STARTF_USESTDHANDLES;
	startup.hStdInput = GetStdHandle(STD_INPUT_HANDLE);
	startup.hStdOutput = GetStdHandle(STD_OUTPUT_HANDLE);
	startup.hStdError = GetStdHandle(STD_ERROR_HANDLE);
	PROCESS_INFORMATION process;
	CreateProcessW(null, cast(LPWSTR) command, null, null, TRUE,
		CREATE_NEW_CONSOLE, null, null, &startup, &process).wenforce("Start isolated console child");
	CloseHandle(process.hThread);
	scope (exit) CloseHandle(process.hProcess);

	if (WaitForSingleObject(process.hProcess, 15_000) != WAIT_OBJECT_0)
	{
		TerminateProcess(process.hProcess, 124);
		assert(false, "Isolated console child timed out");
	}

	DWORD code;
	GetExitCodeProcess(process.hProcess, &code).wenforce("Read console child exit code");
	assert(code == (scenario == "default" ? controlExit : 0), "Unexpected child exit code: " ~ code.to!string);
	assert(scenario != "default" || exists(forceMarker), "Process terminated before force");
}

void main(string[] args)
{
	if (args[1] == "child")
		exercise(args[2] == "ctrl-c" ? CTRL_C_EVENT : CTRL_BREAK_EVENT, args[3]);
	else
		launch(args[0], args[1], args[2]);
}
