module cydo.agent.process;

import cydo.foundation.observed : Observed;

version (unittest) import cydo.foundation.testing : FixtureExitHandshake, HangGuard, TestDir;

version (Posix) version (unittest) import core.sys.posix.signal : SIGKILL, SIGTERM;
version (Posix) version (unittest) import core.sys.posix.unistd : close;
import core.time : Duration, MonoTime, seconds;

import std.exception : assumeWontThrow, enforce;
version (unittest) import std.exception : errnoEnforce;
import std.logger : infof, tracef, warningf;
version (unittest) import std.logger.core : Logger;
import std.path : baseName;
import std.process : Pid, Config;
version (unittest) import std.process : pipe;
version (unittest) import std.process : killProcess = kill, spawnProcess;
public import cydo.foundation.platform.process : EnvironmentEntry, ProcessSpec;
import cydo.foundation.platform.process : ProcessStream;
import cydo.foundation.platform.process : describeOsProcess;
version (Posix) import cydo.foundation.platform.process : closeProcessFd, dupPipe, PreparedProcessStdio, ProcessSignal,
	prepareProcessStdio, signalAgentTree, spawnDetached;
version (linux) import cydo.foundation.platform.process : bufferedPipeBytes, createReportPipe,
	inheritReportPipes;
import std.typecons : Nullable;
version (linux) import std.sumtype : SumType, get, has, match;

import cydo.runtime.launch.sandbox_renderer : renderWrapper, resolvedProcessSpec, usesLinuxWrapper;
import cydo.runtime.launch.types : LaunchLease, LinuxLaunchRecipe, MemoryKill, ProcessLaunch;
version (linux) import cydo.runtime.launch.scope_holder : ScopeHolder;

version (Posix) import ae.net.asockets : FileConnection;
version (Windows) import ae.net.asockets : WindowsPipeConnection, WindowsProcessExitWaiter;
version (Windows) import core.sys.windows.windef : HANDLE;
version (Windows) import cydo.foundation.platform.process : WindowsProcess, WindowsProcessStdio, prepareWindowsProcessStdio, spawnWindowsProcess;
import ae.net.asockets : ConnectionAdapter, ConnectionState, DisconnectType,
    disconnectable, IConnection, LineBufferedAdapter,
	onNextTick, socketManager;
import ae.sys.data : Data;
version (Posix) import ae.sys.process : AsyncWaitReservation, asyncWaitPrepared, prepareAsyncWait;
version (unittest) import ae.sys.process : pendingAsyncWaits;
import ae.sys.timing : setTimeout, TimerTask;
import ae.utils.array : asBytes;
import ae.utils.jsonrpc : JsonRpcRequest, JsonRpcResponse;
import ae.utils.promise : Promise, reject;

import ae.net.jsonrpc.codec : JsonRpcCodec;
import ae.net.jsonrpc.contentlength : ContentLengthAdapter;

/// A command launched through wrappers and sandbox-init.
struct SandboxInitLaunch
{
	ProcessLaunch processLaunch;
	private string[] wrapper;
	private Nullable!LinuxLaunchRecipe recipe;
	ProcessSpec core;
	// These are the sandbox launcher inputs. The wrapper determines the
	// child's environment and cwd, independently of its own.
	string[string] launcherEnv;
	string launcherCwd;
	Nullable!size_t bwrapIndex;
	string memoryScopeSlice;
	bool requireNonInitParent;
	ProcessResourceLimits resourceLimits;

	string[] wrapperArgs()
	{
		return wrapper is null && !recipe.isNull ? renderWrapper(recipe.get, core) : wrapper;
	}

	@property inout(string[]) argv() inout { return core.argv; }
	@property void argv(string[] value) { core.argv = value; }

	this(string[] wrapper, ProcessSpec core, Nullable!size_t bwrapIndex = Nullable!size_t.init,
		string memoryScopeSlice = null, bool requireNonInitParent = false,
		ProcessResourceLimits resourceLimits = ProcessResourceLimits.init)
	{
		this.wrapper = wrapper;
		this.core = core;
		this.bwrapIndex = bwrapIndex;
		this.memoryScopeSlice = memoryScopeSlice;
		this.requireNonInitParent = requireNonInitParent;
		this.resourceLimits = resourceLimits;
	}

	this(string[] wrapper, string[] command, Nullable!size_t bwrapIndex = Nullable!size_t.init,
		string memoryScopeSlice = null, bool requireNonInitParent = false,
		ProcessResourceLimits resourceLimits = ProcessResourceLimits.init)
	{
		this(wrapper, ProcessSpec(command), bwrapIndex, memoryScopeSlice, requireNonInitParent, resourceLimits);
	}
}

version (linux)
	alias InteractiveLaunch = SumType!(ProcessSpec, SandboxInitLaunch);
else
	alias InteractiveLaunch = ProcessSpec;

InteractiveLaunch interactiveLaunch(ref ProcessLaunch launch, string[] argv,
	string memoryScopeSlice = null, bool requireNonInitParent = false,
	bool reportBwrapChild = true, EnvironmentEntry[] driverEnv = null,
	bool useChildEnvForLauncher = false, bool useChildCwdForLauncher = false)
{
	auto core = resolvedProcessSpec(launch, argv);
	if (driverEnv.length)
		core.driverEnv = core.driverEnv ~ driverEnv;
	version (linux)
		if (usesLinuxWrapper(launch))
		{
			Nullable!size_t bwrapIndex;
			if (reportBwrapChild && launch.recipe.bwrapArgs.length)
				bwrapIndex = launch.recipe.scopeArgs.length;
			auto wrapped = SandboxInitLaunch(null, core, bwrapIndex, memoryScopeSlice, requireNonInitParent);
			wrapped.recipe = launch.recipe;
			wrapped.processLaunch = launch;
			version (unittest)
				wrapped.wrapper = launch.testWrapper;
			if (useChildEnvForLauncher)
			{
				wrapped.launcherEnv = core.env.dup;
				foreach (entry; core.driverEnv)
					wrapped.launcherEnv[entry.name] = entry.value;
			}
			if (useChildCwdForLauncher)
				wrapped.launcherCwd = core.cwd;
			return InteractiveLaunch(wrapped);
		}

	version (linux) return InteractiveLaunch(core);
	else return core;
}

const(string[]) invocationArgv(ref const InteractiveLaunch launch)
{
	version (linux)
		return launch.match!((ref const ProcessSpec spec) => spec.argv,
			(ref const SandboxInitLaunch wrapped) => wrapped.argv);
	else
		return launch.argv;
}

InteractiveLaunch withArgv(InteractiveLaunch launch, string[] argv)
{
	version (linux)
		launch.match!((ref ProcessSpec spec) { spec.argv = argv; },
			(ref SandboxInitLaunch wrapped) { wrapped.argv = argv; });
	else
		launch.argv = argv;
	return launch;
}

/// Identity of every field AgentProcess reads to spawn, excluding descriptors
/// allocated per child and stdio set by the process owner.
string invocationIdentity(ref InteractiveLaunch launch)
{
	import cydo.foundation.platform.process : nativeProcessEnvironment;
	import cydo.foundation.json : toJson;
	import std.algorithm : sort;

	string configuration(string[] argv, const string[string] env, string cwd)
	{
		string[][] sortedEnv;
		foreach (name; env.keys.sort())
			sortedEnv ~= [name, env[name]];
		return toJson(argv) ~ "\n" ~ toJson(sortedEnv) ~ "\n" ~ toJson(cwd);
	}

	string direct(ref ProcessSpec spec)
	{
		return "direct\n" ~ configuration(spec.argv, nativeProcessEnvironment(spec), spec.cwd)
			~ "\n" ~ toJson(spec.replaceEnvironment);
	}

	version (linux)
		return launch.match!(direct, (ref SandboxInitLaunch wrapped) {
			return "wrapped\n" ~ configuration(wrapped.wrapperArgs() ~ wrapped.argv,
				wrapped.launcherEnv, wrapped.launcherCwd)
				~ "\n" ~ toJson(wrapped.bwrapIndex)
				~ "\n" ~ toJson(wrapped.memoryScopeSlice)
				~ "\n" ~ toJson(wrapped.requireNonInitParent)
				~ "\n" ~ toJson(wrapped.resourceLimits);
		});
	else
		return direct(launch);
}

version (linux)
@("Interactive and command launch lowerings agree on a direct specification")
unittest
{
	import cydo.runtime.launch.sandbox_renderer : prepareCommandLaunch, renderCommand;
	import cydo.runtime.launch.types : ResolvedSandbox;

	ProcessLaunch launch;
	launch.core = ProcessSpec(env: ["K": "V"], cwd: "/tmp", replaceEnvironment: true,
		baselineEnv: [EnvironmentEntry("HOME", "/tmp")],
		driverEnv: [EnvironmentEntry("EXTRA", "after")]);
	auto argv = ["/bin/true"];
	auto command = renderCommand(launch, resolvedProcessSpec(launch, argv));
	auto interactive = interactiveLaunch(launch, argv);
	assert(interactive.has!ProcessSpec);
	auto spec = interactive.get!ProcessSpec;
	assert(spec.argv == command.argv && spec.env == command.env && spec.cwd == command.cwd);
	assert(spec.replaceEnvironment == command.replaceEnvironment
		&& spec.baselineEnv == command.baselineEnv && spec.driverEnv == command.driverEnv);

	ResolvedSandbox sandbox;
	auto preparedLease = prepareCommandLaunch(sandbox, "/tmp");
	scope (exit) preparedLease.release();
	auto prepared = preparedLease.launch;
	assert(interactiveLaunch(prepared, argv).has!SandboxInitLaunch);
}

version (linux)
@("Sandbox-init rejects a recipe-less launch with native environment or cwd")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;

	assertThrown!AssertError(new AgentProcess(
		SandboxInitLaunch(null, ProcessSpec(["/bin/true"], ["K": "V"], "/tmp"))));
}

version (linux)
@("Interactive invocation identity includes direct configuration and the Linux wrapper")
unittest
{
	import cydo.runtime.launch.sandbox_renderer : prepareCommandLaunch;
	import cydo.runtime.launch.types : ResolvedSandbox;

	auto argv = ["/bin/true"];
	ProcessLaunch launch;
	launch.core.env = ["K": "V"];
	launch.core.cwd = "/tmp";
	string directIdentity()
	{
		auto invocation = interactiveLaunch(launch, argv);
		return invocationIdentity(invocation);
	}
	auto original = directIdentity();
	assert(directIdentity() == original);
	launch.core.env = ["K": "other"];
	assert(directIdentity() != original);
	launch.core.env = ["K": "V"];
	launch.core.cwd = "/";
	assert(directIdentity() != original);
	launch.core.cwd = "/tmp";
	launch.core.replaceEnvironment = true;
	assert(directIdentity() != original);

	ResolvedSandbox firstSandbox, secondSandbox;
	firstSandbox.env = ["CODEX_HOME": "/tmp/first"];
	secondSandbox.env = ["CODEX_HOME": "/tmp/second"];
	auto firstLease = prepareCommandLaunch(firstSandbox, "/tmp");
	scope (exit) firstLease.release();
	auto first = firstLease.launch;
	auto secondLease = prepareCommandLaunch(secondSandbox, "/tmp");
	scope (exit) secondLease.release();
	auto second = secondLease.launch;
	auto left = interactiveLaunch(first, argv);
	auto right = interactiveLaunch(second, argv);
	assert(invocationIdentity(left) != invocationIdentity(right));
}

/// The command executable as requested, and the errno reported by sandbox-init.
struct ExecFailure
{
	string executable;
	int errorNumber;
}

private struct AgentRegistration
{
	ulong id;
	string label;
	int pid;
	MonoTime spawnedAt;
	MonoTime inputClosedAt;
}

struct LiveAgentProcess
{
	AgentRegistration registration;
	alias registration this;
	bool reaped, execStatusSettled, stdoutEOF, stderrEOF, inputClosed;

	string describe(MonoTime now) const
	{
		import std.format : format;

		string yesNo(bool value) { return value ? "yes" : "no"; }
		auto inputAge = inputClosedAt == MonoTime.init ? "" : format(" at -%s", now - inputClosedAt);
		return format("%s (pid %s, age %s, reaped %s, exec status %s, stdout EOF %s, stderr EOF %s, input closed %s%s, os %s)",
			label, pid, now - spawnedAt, yesNo(reaped), execStatusSettled ? "settled" : "unsettled",
			yesNo(stdoutEOF), yesNo(stderrEOF), yesNo(inputClosed), inputAge, describeOsProcess(pid));
	}
}

private enum SetupPhase
{
	preparing, execStatusPipe, bwrapInfoPipe, waitPrepared, pipesDuplicated,
	parentEndsClosed, transportBuilt, execStatusReader, bwrapReportReader, spawning,
}

version (Posix) private int takeFd(ref int fd) nothrow
{
	auto owned = fd;
	fd = -1;
	return owned;
}

private final class AgentProcessRegistry
{
	ulong nextId;
	AgentProcess[ulong] processes;
	Promise!void drained;
	bool forcedShutdown;

	void completeIfEmpty()
	{
		import std.algorithm : any;

		if (drained !is null && !processes.byValue.any!(process => !process.persistenceReader))
			drained.fulfill();
	}
}

private AgentProcessRegistry agentProcesses;

static this()
{
	agentProcesses = new AgentProcessRegistry;
}

LiveAgentProcess[] liveAgentProcesses()
{
	LiveAgentProcess[] live;
	foreach (process; agentProcesses.processes)
		live ~= LiveAgentProcess(process.registration, process.reaped.value, process.execStatusSettled,
			process.stdoutEOF, process.stderrEOF, process.duplex is null || process.duplex.inputClosed);
	return live;
}

void killAllAgentProcesses()
{
	if (agentProcesses.drained !is null)
		agentProcesses.forcedShutdown = true;
	foreach (process; agentProcesses.processes)
	{
		auto registration = process.registration;
		if (process.onForcedShutdown !is null)
		{
			try
			{
				if (process.onForcedShutdown())
					continue;
			}
			catch (Exception e)
				warningf("Could not retire %s pid %s, forcing shutdown: %s",
					registration.label, registration.pid, e.msg);
		}
		try
			process.signalScopeKill();
		catch (Exception e)
		{
			warningf("Could not kill scope of %s pid %s, signalling leader: %s",
				registration.label, registration.pid, e.msg);
			try
				process.thawForEnd();
			catch (Exception thawError)
				warningf("Could not thaw scope of %s pid %s: %s",
					registration.label, registration.pid, thawError.msg);
		}
		try
		{
			if (!process.finishKill())
				infof("not signalling %s pid %s: already reaped", registration.label, registration.pid);
		}
		catch (Exception e)
			warningf("Could not signal %s pid %s: %s", registration.label, registration.pid, e.msg);
	}
}

Promise!void closeAgentProcesses()
{
	enforce(agentProcesses.drained is null, "agent process registry already closed");
	agentProcesses.drained = new Promise!void;
	agentProcesses.completeIfEmpty();
	return agentProcesses.drained;
}

version (unittest) package(cydo)
void withAgentProcessRegistryForTest(scope void delegate() test)
{
	auto previous = agentProcesses;
	agentProcesses = new AgentProcessRegistry;
	scope (exit)
	{
		assert(agentProcesses.processes.length == 0);
		agentProcesses = previous;
	}
	test();
}

enum ProcessPurpose
{
	agent,
	statelessImageFilter,
	// The task session drain owns this reader through confirmed exit.
	// Keep it in the registry for forced shutdown, outside the agent drain.
	copilotPersistenceReader,
}

/// Selects the framing mode for stdout of an AgentProcess.
enum FramingMode { ndjson, contentLength, raw }

public import cydo.runtime.launch.sandbox_renderer : ProcessResourceLimits;

/// Run one line handler, containing any fault and reporting it through
/// `report` (which may be null). Lives outside AgentProcess so the
/// containment contract is testable without a child process or an event loop.
private void runContainedLineHandler(string source, scope void delegate() handler,
	scope void delegate(string source, Exception e) report)
{
	try
		handler();
	catch (Exception e)
	{
		warningf("agent %s line handler error: %s", source, e.msg);
		tracef("agent %s line handler error detail: %s", source, e.toString());
		if (report is null)
			return;
		try
			report(source, e);
		catch (Exception reportError)
			warningf("agent %s line handler error report failed: %s",
				source, reportError.msg);
	}
}

unittest
{
	// 1. a handler that returns normally runs once and reports nothing
	int handled, reported;
	runContainedLineHandler("stdout", { handled++; },
		(string source, Exception e) { reported++; });
	assert(handled == 1 && reported == 0);

	// 2. a throwing handler is contained, and the fault reaches the report
	string reportedSource, reportedMessage;
	runContainedLineHandler("stdout", { throw new Exception("bad line"); },
		(string source, Exception e) {
			reportedSource = source;
			reportedMessage = e.msg;
		});
	assert(reportedSource == "stdout" && reportedMessage == "bad line");

	// 3. with no report hook the fault is still contained
	runContainedLineHandler("stderr", { throw new Exception("bad line"); }, null);

	// 4. a report hook that throws in turn is contained as well: nothing may
	// escape into the event loop, however badly a driver misbehaves
	runContainedLineHandler("stdout", { throw new Exception("bad line"); },
		(string source, Exception e) { throw new Exception("bad report"); });
}

/// Keep the process aware of stdout EOF before notifying the RPC codec.
private final class AgentRpcDisconnectGate : ConnectionAdapter
{
	private void delegate(string, void delegate()) stdoutClosed;

	this(IConnection transport, void delegate(string, void delegate()) stdoutClosed)
	{
		super(transport);
		this.stdoutClosed = stdoutClosed;
	}

	override protected void onDisconnect(string reason, DisconnectType type)
	{
		stdoutClosed(reason, { super.onDisconnect(reason, type); });
	}
}

/// RPC operations on a transport whose disconnect handler is fixed at construction.
package(cydo.agent) final class AgentRpcCodec
{
	private JsonRpcCodec codec;
	private bool delegate() inputClosed;

	this(IConnection connection, IConnection.DisconnectHandler onDisconnect,
		bool delegate() inputClosed = null)
	{
		this.inputClosed = inputClosed;
		codec = new JsonRpcCodec(connection);
		codec.handleDisconnect = onDisconnect;
	}

	@property void handleRequest(Promise!JsonRpcResponse delegate(JsonRpcRequest) handler)
	{
		codec.handleRequest = handler;
	}

	Promise!JsonRpcResponse sendRequest(JsonRpcRequest request, void delegate() onDispatched = null)
	{
		// The codec registers the request before writing. Check writability first.
		if (inputClosed && inputClosed())
			return reject!JsonRpcResponse(new Exception("agent input is closed"));
		Promise!JsonRpcResponse response;
		try
			response = codec.sendRequest(request);
		catch (Exception e)
			return reject!JsonRpcResponse(e);
		if (onDispatched !is null)
			onDispatched();
		return response;
	}

	void sendNotification(JsonRpcRequest request)
	{
		codec.sendNotification(request);
	}
}

/// Notify routes after all promise continuations synchronously reachable from
/// work already queued have drained, including submission commit and ACK,
/// inject forwarding, and final history publication. Chains awaiting further
/// I/O are outside this boundary. Entry points before fanout still follow the
/// retiring-state rules.
package(cydo.agent) void scheduleOwnerExit(void delegate() fanout)
{
	// Arm the timer from a tick so epoll cannot run it in the I/O batch
	// that reported exit, before the promise queue drains.
	onNextTick(socketManager, { setTimeout(fanout, Duration.zero); });
}

/// Readiness remains open until the owner reports its terminal event.
package(cydo.agent) struct ReadinessQueue
{
	private enum State { pending, open, closed }
	private State state;
	private Exception error;

	private struct Waiter
	{
		void delegate() ready;
		void delegate(Exception) failed;
	}
	private Waiter[] waiting;

	@property bool isOpen() const { return state == State.open; }

	void wait(void delegate() ready, void delegate(Exception) failed)
	{
		final switch (state)
		{
		case State.pending:
			waiting ~= Waiter(ready, failed);
			break;
		case State.open:
			try
				ready();
			catch (Exception e)
				failed(e);
			break;
		case State.closed:
			failed(error);
			break;
		}
	}

	void open()
	{
		enforce(state == State.pending, "Readiness must be pending to open");
		state = State.open;
		auto batch = waiting;
		waiting = null;
		foreach (waiter; batch)
			wait(waiter.ready, waiter.failed);
	}

	void close(Exception failure)
	{
		enforce(state != State.closed, "Readiness already closed");
		state = State.closed;
		error = failure;
		auto batch = waiting;
		waiting = null;
		foreach (waiter; batch)
			waiter.failed(error);
	}
}

/// Grace before starting escalation for an RPC child.

version (Posix) private final class AgentInputPipe : FileConnection
{
	this(int fd) { super(fd); }

	void forceClose(string reason)
	{
		// The socket error path also closes a connection awaiting a flush.
		if (state == ConnectionState.disconnecting)
			onError(reason);
		else if (state.disconnectable)
			disconnect(reason, DisconnectType.error);
	}
}

else version (Windows) private final class AgentInputPipe : WindowsPipeConnection
{
	this(HANDLE handle) { super(handle); }

	void forceClose(string reason)
	{
		if (state.disconnectable)
			disconnect(reason, DisconnectType.error);
	}
}

version (Posix) private final class AgentReadPipe : FileConnection
{
	this(int fd) { super(fd); }

	version (linux)
	{
		private int bufferedBytes;

		// Drain only the bytes already available when this pass starts.
		// A live peer can keep writing without delaying the ending callback.
		void drainAvailable()
		{
			if (!notifyRead)
				return;
			bufferedBytes = bufferedPipeBytes(socket.handle);
			scope (exit) bufferedBytes = 0;
			while (bufferedBytes > 0 && notifyRead)
				onReadable();
		}

		override protected sizediff_t doReceive(scope void[] buffer)
		{
			import std.algorithm : min;

			if (bufferedBytes == 0)
				return super.doReceive(buffer);
			auto count = super.doReceive(buffer[0 .. min(buffer.length, cast(size_t) bufferedBytes)]);
			if (count > 0)
				bufferedBytes -= cast(int) count;
			return count;
		}
	}
}

else version (Windows) private alias AgentReadPipe = WindowsPipeConnection;

/// Suspend read interest below framing and codec ownership.
private final class AgentReadGate : ConnectionAdapter
{
	private bool held;

	this(AgentReadPipe connection) { super(connection); }

	version (linux) void drainAvailable() { (cast(AgentReadPipe) next).drainAvailable(); }

	override @property void handleReadData(ReadDataHandler handler)
	{
		readDataHandler = handler;
		updateReadInterest();
	}

	void setHeld(bool value)
	{
		assert(held != value);
		held = value;
		updateReadInterest();
	}

	private void updateReadInterest()
	{
		next.handleReadData = !held && readDataHandler ? &onReadData : null;
	}
}

/// Read-side lifetime follows stdout. Closing or losing stdin leaves stdout open.
private final class AgentDuplex : ConnectionAdapter
{
	private AgentInputPipe writer;

	this(AgentReadGate reader, AgentInputPipe writer)
	{
		super(reader);
		this.writer = writer;
		writer.handleBufferFlushed = &onBufferFlushed;
	}

	@property bool inputClosed() { return !writer.state.disconnectable; }

	void closeInput()
	{
		if (!inputClosed)
			writer.disconnect("closing stdin", DisconnectType.requested);
	}

	override void send(scope Data[] data, int priority)
	{
		// RPC replies may settle asynchronously after input closes. Requests
		// and line-based writes check the input before entering the transport.
		if (!inputClosed)
			writer.send(data, priority);
	}

	override void disconnect(string reason = defaultDisconnectReason,
		DisconnectType type = DisconnectType.requested)
	{
		if (state.disconnectable)
			super.disconnect(reason, type);
	}

	override protected void onDisconnect(string reason, DisconnectType type)
	{
		closeInput();
		super.onDisconnect(reason, type);
	}
}

enum ProcessEnding { transportLost, reaped }

/// Manages a child process with event-loop-integrated I/O.
/// Uses FileConnection for the pipes and a framing adapter for message splitting.
class AgentProcess
{
	version (Posix) private Pid pid;
	version (Windows) private WindowsProcess nativeChild;
	private AgentRegistration registration;
	private LaunchLease launchLease;
	private bool persistenceReader;
	version (unittest) package(cydo) static void delegate(SetupPhase) setupFaultForTest;
	private AgentProcessRegistry registry;
	private ConnectionAdapter stdoutLines;
	private ConnectionAdapter stderrLines;
	private AgentDuplex duplex;
	private Observed!bool reaped;
	private AgentReadGate stdoutGate, stderrGate;
	private enum Reads { live, held, drainingLoss, drainingReap }
	private Reads reads;
	private void delegate() deferredStdoutClose;
	private string heldStdinLoss;
	private bool terminateRequested;
	private bool closeAfterTerminate;
	version (linux)
	{
		private enum BwrapReportState { absent, pending, settled }
		private BwrapReportState bwrapReportState;
		private int bwrapChild;
	}
	// ae can reap several Pids before dispatching their callbacks one at a time.
	@property bool canKill() const { return !reaped; }
	version (Posix) private @property bool childHandleLive() const { return pid.processID >= 0; }
	else version (Windows) private @property bool childHandleLive() const { return nativeChild.job !is null; }
	private int exitStatus;
	private bool terminationSignalSent_;

	/// True after reap if CyDo signalled the launch or POSIX wait reported a signal.
	@property bool terminatedBySignal() const
	{
		version (Posix)
			if (exitStatus < 0)
				return true;
		version (linux)
			if (scopeKilled)
				return true;
		return terminationSignalSent_;
	}
	private bool stdoutEOF;
	private bool stderrEOF;

	private bool codecAttached;
	private bool retiring;
	private enum Phase { running, ending, exited }
	private Observed!Phase phase_;
	private TimerTask pipeDrainTimer;
	version (linux) version (unittest) private void delegate() onLaunchSettledForTest;
	private bool execStatusSettled = true;
	private void delegate()[] launchSettledHandlers;
	private Nullable!ExecFailure execFailure_;
	private Nullable!MemoryKill memoryKill_;
	version (linux)
	{
		private string memoryScopeSlice;
		private ScopeHolder scopeHolder;
		private bool scopeKilled;
	}

	void delegate(string line) onStdoutLine;
	/// Raw stdout closure. Codec owners receive attachJsonRpcCodec's onDisconnect.
	void delegate() onStdoutClosed;
	void delegate(string line) onStderrLine;
	void delegate(int status) onExit;
	void delegate(ProcessEnding cause, string reason) onEnding;
	package(cydo.agent) bool delegate() onForcedShutdown;
	/// Stdin stopped accepting writes, independently of ending and exit.
	void delegate() onInputClosed;
	void delegate() onReaped;
	void delegate() onHeldReaped;
	void delegate() onStateChanged;

	private void notifyStateChanged()
	{
		if (onStateChanged)
			onStateChanged();
	}

	/// Called when a line handler throws. These handlers run from the socket
	/// event loop, which has no way to attribute a fault to one agent: an
	/// exception that escapes unwinds out of the loop and ends the process,
	/// so a single session's bad line would take down every other session
	/// with it. Faults are contained here and reported through this hook
	/// instead; drivers set it to surface the fault on the affected task.
	void delegate(string source, Exception e) onLineHandlerError;

	/// Spawn a child process with the given arguments and optional environment/workdir.
	/// If noStdin is true, stdin is redirected from /dev/null (no Duplex needed).
	/// logName labels the process in lifecycle logs and enables message tracing.
	/// Set traceMessages to false to keep a labelled process's stdout and stdin
	/// out of the trace when it carries bulk non-protocol output.
	/// Closing input preserves stdout and stderr. rawStderr bypasses line buffering.
	this(string[] args, string[string] env = null, string workDir = null, bool noStdin = false,
		FramingMode mode = FramingMode.ndjson, string logName = null,
		bool rawStderr = false,
		ProcessPurpose purpose = ProcessPurpose.agent, bool traceMessages = true)
	{
		this(ProcessSpec(args, env, workDir), noStdin, mode, logName, rawStderr, purpose, traceMessages);
	}

	this(ProcessSpec launch, bool noStdin = false, FramingMode mode = FramingMode.ndjson,
		string logName = null, bool rawStderr = false, ProcessPurpose purpose = ProcessPurpose.agent,
		bool traceMessages = true)
	{
		configureStdio(launch, noStdin);
		SetupPhase phase;
		int execStatusFd = -1, bwrapInfoFd = -1;
		auto label = logName;
		try
		{
			label = setupLabel(launch.argv, logName);
			advanceSetupPhase(phase, SetupPhase.preparing);
			initialize(launch, Config.none, noStdin, mode, logName,
				rawStderr, purpose, traceMessages, label, phase, execStatusFd, bwrapInfoFd);
		}
		catch (Exception e)
		{
			logSetupFailure(label, purpose, phase, e);
			throw e;
		}
	}

	version (linux)
	this(InteractiveLaunch launch, bool noStdin = false, FramingMode mode = FramingMode.ndjson,
		string logName = null, bool rawStderr = false, ProcessPurpose purpose = ProcessPurpose.agent,
		bool traceMessages = true)
	{
		if (launch.has!ProcessSpec)
			this(launch.get!ProcessSpec, noStdin, mode, logName, rawStderr, purpose, traceMessages);
		else
			this(launch.get!SandboxInitLaunch, noStdin, mode, logName, rawStderr, purpose, traceMessages);
	}

	version (Posix) this(SandboxInitLaunch launch, bool noStdin = false, FramingMode mode = FramingMode.ndjson, string logName = null,
		bool rawStderr = false,
		ProcessPurpose purpose = ProcessPurpose.agent, bool traceMessages = true)
	{
		assert(!launch.recipe.isNull || launch.wrapper !is null
			|| (launch.core.env.length == 0 && launch.core.cwd.length == 0
				&& launch.core.baselineEnv.length == 0 && launch.core.driverEnv.length == 0
				&& !launch.core.replaceEnvironment),
			"SandboxInitLaunch needs a wrapper to apply the core environment and cwd");
		if (launch.processLaunch.artifacts !is null)
			launchLease = launch.processLaunch.hold();
		scope (failure)
			if (launchLease !is null)
				launchLease.release();
		configureStdio(launch.core, noStdin);
		SetupPhase phase;
		auto label = logName;
		try
		{
			label = setupLabel(launch.core.argv, logName);
			advanceSetupPhase(phase, SetupPhase.preparing);
			version (linux)
			{
				import std.conv : to;
				import cydo.foundation.process : resolveSpawnExecutable;
				import cydo.runtime.launch.sandbox_renderer : SandboxInitArgs, sandboxInitArgs;

				memoryScopeSlice = launch.memoryScopeSlice;
				advanceSetupPhase(phase, SetupPhase.execStatusPipe);
				auto fds = createReportPipe("Create exec status pipe");
				auto writer = fds[1];
				scope (exit) closeProcessFd(writer);
				scope (exit) if (fds[0] >= 0) closeProcessFd(fds[0]);

				auto wrapper = launch.wrapperArgs();
				int[2] infoFds = [-1, -1];
				scope (exit) foreach (fd; infoFds)
					if (fd >= 0) closeProcessFd(fd);
				if (!launch.bwrapIndex.isNull)
				{
					advanceSetupPhase(phase, SetupPhase.bwrapInfoPipe);
					auto index = launch.bwrapIndex.get + 1;
					infoFds = createReportPipe("Create bwrap info pipe");
					wrapper = wrapper[0 .. index] ~ ["--info-fd", infoFds[1].to!string] ~ wrapper[index .. $];
				}
				auto childFds = [writer];
				if (infoFds[1] >= 0)
					childFds ~= infoFds[1];

				auto command = wrapper
					~ sandboxInitArgs(SandboxInitArgs(Nullable!int(writer), launch.requireNonInitParent))
					~ launch.core.argv;
				command[0] = resolveSpawnExecutable(command[0]);
				auto args = sandboxInitArgs(SandboxInitArgs(keepFds: childFds,
					resourceLimits: launch.resourceLimits)) ~ command;
				label = setupLabel(args, logName);
				auto process = ProcessSpec(args, launch.launcherEnv, launch.launcherCwd,
					stdin: launch.core.stdin, stdout: launch.core.stdout, stderr: launch.core.stderr);
				initialize(process, Config.inheritFDs, noStdin, mode, logName,
					rawStderr, purpose, traceMessages, label, phase, fds[0], infoFds[0], launch.core.argv[0], childFds);
			}
			else
			{
				// A native Windows port could report CreateProcess's ERROR_FILE_NOT_FOUND.
				auto args = launch.wrapperArgs() ~ launch.core.argv;
				int execStatusFd = -1, bwrapInfoFd = -1;
				label = setupLabel(args, logName);
				auto process = ProcessSpec(args, launch.launcherEnv, launch.launcherCwd,
					stdin: launch.core.stdin, stdout: launch.core.stdout, stderr: launch.core.stderr);
				initialize(process, Config.none, noStdin, mode, logName,
					rawStderr, purpose, traceMessages, label, phase, execStatusFd, bwrapInfoFd);
			}
		}
		catch (Exception e)
		{
			logSetupFailure(label, purpose, phase, e);
			throw e;
		}
	}

	private static string setupLabel(string[] args, string logName)
	{
		return logName.length || !args.length ? logName : baseName(args[0]);
	}

	private static void advanceSetupPhase(ref SetupPhase phase, SetupPhase next)
	{
		phase = next;
		version (unittest)
			if (setupFaultForTest !is null)
				setupFaultForTest(phase);
	}

	private void logSetupFailure(string label, ProcessPurpose purpose, SetupPhase phase, Exception error)
	{
		warningf("agent process setup failed before spawn: %s purpose %s phase %s: %s: %s",
			label, purpose, phase, typeid(error).name, error.msg);
		tracef("agent process setup failed detail: %s", error.toString());
	}

	private static void configureStdio(ref ProcessSpec launch, bool noStdin)
	{
		launch.stdin = noStdin ? ProcessStream.discard : ProcessStream.pipe;
		launch.stdout = ProcessStream.pipe;
		if (launch.stderr != ProcessStream.otherOutput)
			launch.stderr = ProcessStream.pipe;
	}

	private void initialize(ProcessSpec launch, Config config,
		bool noStdin, FramingMode mode, string logName, bool rawStderr,
		ProcessPurpose purpose, bool traceMessages, string label, ref SetupPhase phase,
		ref int execStatusFd, ref int bwrapInfoFd,
		string executable = null, int[] childFds = null)
	{
		if (purpose == ProcessPurpose.agent)
		{
			registry = agentProcesses;
			enforce(registry.drained is null, "agent spawn during shutdown");
		}
		else if (purpose == ProcessPurpose.copilotPersistenceReader)
		{
			registry = agentProcesses;
			enforce(!registry.forcedShutdown, "Copilot persistence reader spawn during forced shutdown");
			persistenceReader = true;
		}
		const mergeOutput = launch.stderr == ProcessStream.otherOutput;
		AgentInputPipe stdinConn;
		AgentReadPipe stdoutConn, stderrConn;
		scope (failure)
		{
			if (stdinConn !is null)
				stdinConn.forceClose("agent setup failed");
			if (stdoutConn !is null)
				stdoutConn.disconnect("agent setup failed", DisconnectType.requested);
			if (stderrConn !is null)
				stderrConn.disconnect("agent setup failed", DisconnectType.requested);
		}
		version (Posix)
		{
			AsyncWaitReservation reservation;
			PreparedProcessStdio io;
		}
		else version (Windows)
		{
			WindowsProcessExitWaiter waiter;
			WindowsProcessStdio io;
		}
		version (Windows)
			waiter = new WindowsProcessExitWaiter();
		version (Windows) scope (failure) waiter.cancel();
		version (Windows)
			io = prepareWindowsProcessStdio(launch);
		version (Windows) scope (exit) io.close();
		version (Posix)
		{
			reservation = prepareAsyncWait();
			advanceSetupPhase(phase, SetupPhase.waitPrepared);
			io = prepareProcessStdio(launch);

			int stdinFd = -1, stdoutFd = -1, stderrFd = -1;
			scope (exit)
			{
				if (stdinFd >= 0) closeProcessFd(stdinFd);
				if (stdoutFd >= 0) closeProcessFd(stdoutFd);
				if (stderrFd >= 0) closeProcessFd(stderrFd);
			}
			if (!noStdin)
				stdinFd = dupPipe(io.parentStdin.fileno, "stdin");
			stdoutFd = dupPipe(io.parentStdout.fileno, "stdout");
			if (!mergeOutput)
				stderrFd = dupPipe(io.parentStderr.fileno, "stderr");
			advanceSetupPhase(phase, SetupPhase.pipesDuplicated);

			if (!noStdin)
				io.parentStdin.close();
			io.parentStdout.close();
			if (!mergeOutput)
				io.parentStderr.close();
			advanceSetupPhase(phase, SetupPhase.parentEndsClosed);

			if (!noStdin)
				stdinConn = new AgentInputPipe(takeFd(stdinFd));
			stdoutConn = new AgentReadPipe(takeFd(stdoutFd));

			if (!mergeOutput)
				stderrConn = new AgentReadPipe(takeFd(stderrFd));
		}
		else version (Windows)
		{
			advanceSetupPhase(phase, SetupPhase.waitPrepared);
			if (!noStdin)
				stdinConn = new AgentInputPipe(io.takeParent(0));
			stdoutConn = new AgentReadPipe(io.takeParent(1));
			if (!mergeOutput)
				stderrConn = new AgentReadPipe(io.takeParent(2));
		}

		stdoutGate = new AgentReadGate(stdoutConn);
		IConnection output = stdoutGate;
		if (!noStdin)
		{
			duplex = new AgentDuplex(stdoutGate, stdinConn);
			stdinConn.handleDisconnect = &onStdinDisconnect;
			output = duplex;
		}
		ConnectionAdapter framedConn;
		if (mode == FramingMode.contentLength)
			framedConn = new ContentLengthAdapter(output);
		else if (mode == FramingMode.raw)
			framedConn = new ConnectionAdapter(output);
		else
			framedConn = new LineBufferedAdapter(output, "\n");
		stdoutLines = logName.length && traceMessages ? new LoggingAdapter(framedConn, logName) : framedConn;

		stdoutLines.handleReadData = (Data data) {
			if (onStdoutLine)
			{
				auto text = cast(string) data.toGC();
				contained("stdout", { onStdoutLine(text); });
			}
		};

		stdoutLines.handleDisconnect = &onStdoutDisconnect;

		stderrEOF = mergeOutput;
		if (!mergeOutput)
		{
			stderrGate = new AgentReadGate(stderrConn);
			if (rawStderr)
				stderrLines = new ConnectionAdapter(stderrGate);
			else
				stderrLines = new LineBufferedAdapter(stderrGate, "\n");
			stderrLines.handleReadData = (Data data) {
				if (onStderrLine)
				{
					auto text = cast(string) data.toGC();
					contained("stderr", { onStderrLine(text); });
				}
			};
			stderrLines.handleDisconnect = (string, DisconnectType) {
				stderrEOF = true;
				tryFireExit();
			};
		}

		advanceSetupPhase(phase, SetupPhase.transportBuilt);
		version (Posix)
		{
			FileConnection execStatusConn, bwrapReportConn;
			scope (failure)
			{
				if (bwrapReportConn !is null)
				{
					bwrapReportConn.handleDisconnect = null;
					bwrapReportConn.disconnect("agent setup failed", DisconnectType.requested);
				}
				if (execStatusConn !is null)
				{
					execStatusConn.handleDisconnect = null;
					execStatusConn.disconnect("agent setup failed", DisconnectType.requested);
				}
			}
			if (execStatusFd >= 0)
			{
				execStatusConn = readExecStatus(takeFd(execStatusFd), executable);
				advanceSetupPhase(phase, SetupPhase.execStatusReader);
			}
			version (linux)
			if (bwrapInfoFd >= 0)
			{
				bwrapReportState = BwrapReportState.pending;
				bwrapReportConn = readBwrapReport(takeFd(bwrapInfoFd));
				advanceSetupPhase(phase, SetupPhase.bwrapReportReader);
			}

			auto argv = launch.argv;
			auto env = launch.env;
			tracef("Spawning agent process: %s", argv);
			tracef("Environment: %s", env);
			advanceSetupPhase(phase, SetupPhase.spawning);
			version (linux)
				inheritReportPipes(childFds);
			auto spawned = spawnDetached(launch, io, config);
			publish(reservation, spawned, label, noStdin);
		}
		else version (Windows)
		{
			advanceSetupPhase(phase, SetupPhase.spawning);
			nativeChild = spawnWindowsProcess(launch, io);
			bindChildState();
			waiter.start(nativeChild.process, &onChildReaped);
			registerChild(label, nativeChild.pid, noStdin);
		}
	}

	/// Everything after a successful spawn: a throw here would orphan the child.
	version (Posix) private void publish(ref AsyncWaitReservation reservation, Pid spawned, string label, bool noStdin) nothrow
	{
		pid = spawned;
		bindChildState();
		asyncWaitPrepared(reservation, spawned, &onChildReaped);
		registerChild(label, spawned.processID, noStdin);
	}

	private void bindChildState() nothrow
	{
		reaped.bind(&notifyStateChanged);
		phase_.bind(&notifyStateChanged);
		assumeWontThrow(notifyStateChanged());
	}

	private void registerChild(string label, int osPid, bool noStdin) nothrow
	{
		if (registry !is null)
		{
			registration = AgentRegistration(++registry.nextId, label, osPid, MonoTime.currTime);
			if (noStdin)
				registration.inputClosedAt = registration.spawnedAt;
			registry.processes[registration.id] = this;
		}
		assumeWontThrow(tracef("agent process spawned: %s pid %s", label, osPid));
	}

	private void onChildReaped(int status)
	{
		const wasInputClosed = inputClosed;
		version (Windows) nativeChild.close();
		version (linux)
		if (scopeHolder !is null)
		{
			if (scopeKilled)
				scopeHolder.release();
			else
			{
				if (frozen)
				{
					import core.stdc.errno : ENODEV, ENOENT;
					import std.exception : ErrnoException;

					try
						scopeHolder.setFrozen(false);
					catch (ErrnoException e)
					{
						if (e.errno != ENOENT && e.errno != ENODEV)
							throw e;
					}
				}
				memoryKill_ = scopeHolder.classifyAndRelease(status);
			}
			scopeHolder = null;
			if (!memoryKill_.isNull)
				infof("memory kill of %s pid %d: %s", registration.label, registration.pid, memoryKill_.get);
		}
		reaped = true;
		exitStatus = status;
		if (!wasInputClosed && onInputClosed)
			onInputClosed();
		final switch (reads)
		{
		case Reads.held:
			if (onHeldReaped)
				onHeldReaped();
			break;
		case Reads.drainingLoss:
			heldStdinLoss = null;
			reads = Reads.drainingReap;
			goto case Reads.drainingReap;
		case Reads.drainingReap:
			tryFireExit();
			break;
		case Reads.live:
			finishReap();
			tryFireExit();
			break;
		}
	}

	private void finishReap()
	{
		if (onReaped)
			onReaped();
		beginEnding(ProcessEnding.reaped, "agent process exited");
		if (duplex !is null)
			duplex.writer.forceClose("child exited");
	}

	version (Posix) private FileConnection readExecStatus(int fd, string executable)
	{
		execStatusSettled = false;
		int errorNumber;
		size_t received;
		auto connection = new FileConnection(fd);
		connection.handleReadData = (Data data) {
			auto bytes = data.toGC();
			enforce(bytes.length <= int.sizeof - received, "Invalid exec status size");
			errorNumber.asBytes[received .. received + bytes.length] = bytes[];
			received += bytes.length;
		};
		connection.handleDisconnect = (string, DisconnectType) {
			enforce(received == 0 || received == int.sizeof, "Invalid exec status size");
			if (received != 0)
				execFailure_ = ExecFailure(executable, errorNumber);
			execStatusSettled = true;
			settleLaunch();
			tryFireExit();
		};
		return connection;
	}

	version (linux)
	private static int parseBwrapChildPid(string report)
	{
		import cydo.foundation.json : JSONName, JSONPartial, jsonParse;

		@JSONPartial static struct BwrapReport
		{
			@JSONName("child-pid") int childPid;
		}

		auto childPid = jsonParse!BwrapReport(report).childPid;
		enforce(childPid > 0, "Invalid bwrap child PID");
		return childPid;
	}

	version (linux)
	version (Posix) private FileConnection readBwrapReport(int fd)
	{
		string report;
		auto connection = new FileConnection(fd);
		connection.handleReadData = (Data data) { report ~= cast(string) data.toGC(); };
		connection.handleDisconnect = (string, DisconnectType) {
			bwrapReportState = BwrapReportState.settled;
			if (report.length)
				bwrapChild = parseBwrapChildPid(report);
			settleLaunch();
		};
		return connection;
	}

	/// Available in and after the exit callback.
	@property Nullable!MemoryKill memoryKill()
	{
		enforce(exited, "Memory kill is only available after process exit");
		return memoryKill_;
	}

	@property Nullable!ExecFailure execFailure()
	{
		enforce(exited, "Exec failure is only available after exit");
		return execFailure_;
	}

	/// Run a line handler, keeping any fault out of the socket event loop.
	private void contained(string source, scope void delegate() handler)
	{
		runContainedLineHandler(source, handler, onLineHandlerError);
	}

	/// Deliver exit after reaping the child and draining both read pipes.
	private void tryFireExit()
	{
		if (!reaped || reads == Reads.held || exited || !execStatusSettled)
			return;
		if (stdoutEOF && stderrEOF)
		{
			if (reads == Reads.drainingReap)
			{
				reads = Reads.live;
				finishReap();
				if (auto notify = deferredStdoutClose)
				{
					deferredStdoutClose = null;
					notify();
				}
			}
			assert(phase_ == Phase.ending);
			phase_ = Phase.exited;
			if (pipeDrainTimer !is null)
			{
				pipeDrainTimer.cancel();
				pipeDrainTimer = null;
			}
			if (registry !is null)
			{
				const removed = registry.processes.remove(registration.id);
				assert(removed);
				tracef("agent process exited: %s (pid %s, status %s, age %s)",
					registration.label, registration.pid, exitStatus,
					MonoTime.currTime - registration.spawnedAt);
				if (!persistenceReader)
					registry.completeIfEmpty();
			}
			if (launchLease !is null)
				launchLease.release();
			if (onExit)
				onExit(exitStatus);
		}
		else if (pipeDrainTimer is null)
		{
			pipeDrainTimer = setTimeout({
				pipeDrainTimer = null;
				disconnectReadPipes("pipe drain after exit");
			}, 2.seconds);
		}
	}

	/// Send a message to the process stdin. The framing adapter handles encoding.
	void sendMessage(string line)
	{
		enforce(!inputClosed, "agent input is closed");
		stdoutLines.send(Data(line.asBytes));
	}

	private void onStdinDisconnect(string reason, DisconnectType type)
	{
		scope (exit)
			if (!reaped && onInputClosed)
				onInputClosed();
		if (type == DisconnectType.requested)
			return;
		if (reads == Reads.held)
			heldStdinLoss = reason;
		else if (reads == Reads.live)
			beginEnding(ProcessEnding.transportLost, reason);
	}

	private void onStdoutDisconnect(string reason, DisconnectType)
	{
		finishStdout(reason, { if (onStdoutClosed) onStdoutClosed(); });
	}

	private void finishStdout(string reason, void delegate() notify)
	{
		assert(reads != Reads.held);
		stdoutEOF = true;
		scope (exit) tryFireExit();
		if (reads == Reads.drainingLoss || reads == Reads.drainingReap)
		{
			deferredStdoutClose = notify;
			return;
		}
		notify();
		beginEnding(ProcessEnding.transportLost, reason);
	}

	private void beginEnding(ProcessEnding cause, string reason)
	{
		if (phase_ != Phase.running)
			return;
		phase_ = Phase.ending;
		if (onEnding)
			onEnding(cause, reason);
	}

	@property bool inputClosed() { return reaped || duplex is null || duplex.inputClosed; }
	@property bool exited() const { return phase_ == Phase.exited; }

	/// Transfer framing to a codec. Hold EOF below it until the process drain
	/// completes, then let the codec reject pending requests and notify its owner.
	package(cydo.agent) AgentRpcCodec attachJsonRpcCodec(
		IConnection.DisconnectHandler onDisconnect = null)
	{
		enforce(!codecAttached && !stdoutEOF,
			"JSON-RPC codec requires an open process transport without a codec");
		codecAttached = true;
		auto transport = new AgentRpcDisconnectGate(stdoutLines, &finishStdout);
		return new AgentRpcCodec(transport, onDisconnect, () => inputClosed);
	}

	/// The child's Phobos Pid; negative `processID` once waited on.
	version (Posix) @property Pid processId() { return pid; }
	@property int osPid() const
	{
		version (Posix) return pid.processID;
		else version (Windows) return nativeChild.pid;
	}

	package(cydo.agent) @property int registeredPid() const { return registration.pid; }

	/// Abort output collection for a bounded stateless filter.
	void disconnectReadPipes(string reason)
	{
		if (!stdoutEOF)
			stdoutLines.disconnect(reason, DisconnectType.error);
		if (!stderrEOF)
			stderrLines.disconnect(reason, DisconnectType.error);
	}

	/// Close stdin while preserving stdout and stderr.
	void closeInput()
	{
		thawForEnd();
		if (terminateRequested && !launchSettled)
		{
			closeAfterTerminate = true;
			return;
		}
		if (duplex !is null && !duplex.inputClosed)
		{
			registration.inputClosedAt = MonoTime.currTime;
			version (unittest)
				if (beforeInputClose !is null)
					beforeInputClose();
			duplex.closeInput();
		}
	}

	@property bool frozen() const { return reads == Reads.held; }

	@property string pauseUnavailable() const
	{
		if (!launchSettled)
			return "Task is starting";
		version (linux)
			if (scopeHolder !is null && canKill)
				return null;
		return "Agent scope unavailable";
	}

	void setFrozen(bool frozen)
	{
		version (linux)
		{
			assert(frozen != this.frozen);
			if (frozen)
			{
				assert(pauseUnavailable is null);
				scopeHolder.setFrozen(true);
				holdReads();
			}
			else
			{
				if (!reaped)
					scopeHolder.setFrozen(false);
				releaseReads();
			}
		}
		else
			assert(0, "Freezing requires Linux");
	}

	private void holdReads()
	{
		assert(reads == Reads.live && !reaped && !stdoutEOF);
		reads = Reads.held;
		stdoutGate.setHeld(true);
		if (stderrGate !is null)
			stderrGate.setHeld(true);
	}

	version (unittest) package(cydo.agent) void delegate() beforeReadRelease;

	private void releaseReads()
	{
		assert(reads == Reads.held);
		version (unittest)
			if (beforeReadRelease !is null)
				beforeReadRelease();
		if (reaped)
		{
			heldStdinLoss = null;
			reads = Reads.drainingReap;
		}
		else if (heldStdinLoss !is null)
		{
			reads = Reads.drainingLoss;
			version (linux)
				onNextTick(socketManager, &deliverHeldStdinLoss);
			else
				assert(false, "Freezing requires Linux");
		}
		else
			reads = Reads.live;
		stdoutGate.setHeld(false);
		if (stderrGate !is null)
			stderrGate.setHeld(false);
		tryFireExit();
	}

	version (linux) private void deliverHeldStdinLoss()
	{
		if (reads != Reads.drainingLoss)
			return; // Reap took ownership of the drain.
		stdoutGate.drainAvailable();
		if (stderrGate !is null)
			stderrGate.drainAvailable();
		reads = Reads.live;
		auto reason = heldStdinLoss;
		heldStdinLoss = null;
		beginEnding(ProcessEnding.transportLost, reason);
		if (auto notify = deferredStdoutClose)
		{
			deferredStdoutClose = null;
			notify();
		}
	}

	package(cydo.agent) void thawForEnd()
	{
		if (frozen)
			setFrozen(false);
	}

	version (unittest) package(cydo.agent) void delegate(int) beforeSignal;
	version (unittest) package(cydo.agent) void delegate() beforeInputClose;

	version (Posix) private bool signalTree(ProcessSignal signal, Nullable!int bwrapTarget = Nullable!int.init)
	{
		return signalAgentTree(pid, signal, bwrapTarget, {
			if (signal == ProcessSignal.terminate)
				infof("signal SIGTERM to %s pid %s", registration.label, pid.processID);
			version (unittest)
				if (beforeSignal !is null)
					beforeSignal(cast(int) signal);
		});
	}

	/// Signal the attached scope before committing the task's user-kill state.
	void signalScopeKill()
	{
		version (linux)
			if (scopeHolder !is null && !scopeKilled)
			{
				scopeHolder.kill();
				scopeKilled = true;
			}
	}

	/// Force-kill this process and its attached scope.
	bool kill()
	{
		signalScopeKill();
		return finishKill();
	}

	private bool finishKill()
	{
		if (frozen)
			releaseReads();
		version (linux)
			if (scopeKilled && !reaped)
				return true;
		if (!childHandleLive)
			return false;
		version (Posix)
		{
			terminationSignalSent_ |= signalTree(ProcessSignal.kill);
			infof("signal SIGKILL to %s pid %s",
				registry is null ? "image filter" : registration.label, pid.processID);
		}
		else version (Windows)
		{
			nativeChild.kill();
			terminationSignalSent_ = true;
		}
		return true;
	}

	/// Request one cooperative shutdown signal, delivered once the launch chain
	/// has settled. A pending request also defers closeInput.
	package(cydo.agent) void terminate()
	{
		if (terminateRequested)
			return;
		if (!childHandleLive)
		{
			thawForEnd();
			return;
		}
		terminateRequested = true;
		if (launchSettled)
			deliverTerminate();
	}

	/// Startup channels are settled: sandbox-init has exec'd the agent (or, as
	/// namespace PID 1, has blocked the signals it forwards, which happens before
	/// the fork that leads to exec-status EOF), and any bwrap child is known.
	/// A SIGTERM sent earlier can be discarded by a bwrap --as-pid-1 child that
	/// has not yet exec'd sandbox-init.
	private @property bool launchSettled() const
	{
		version (linux)
		if (bwrapReportState == BwrapReportState.pending)
			return false;
		return execStatusSettled;
	}

	package(cydo.agent) void whenLaunchSettled(void delegate() callback)
	{
		if (callback is null)
			return;
		if (launchSettled)
			callback();
		else
			launchSettledHandlers ~= callback;
	}

	private void settleLaunch()
	{
		if (!launchSettled)
			return;
		version (linux) attachScopeHolder();
		if (terminateRequested)
			deliverTerminate();
		auto handlers = launchSettledHandlers;
		launchSettledHandlers = null;
		foreach (handler; handlers)
			handler();
		version (linux) version (unittest)
			if (auto notify = onLaunchSettledForTest)
			{
				onLaunchSettledForTest = null;
				notify();
			}
	}

	version (linux)
	private void attachScopeHolder()
	{
		import core.stdc.errno : ENODEV, ENOENT, ESRCH;
		import std.exception : ErrnoException;

		assert(scopeHolder is null);
		if (memoryScopeSlice.length == 0 || pid.processID < 0 || !execFailure_.isNull)
			return;
		try
			scopeHolder = ScopeHolder.attach(pid.processID, memoryScopeSlice, registration.label);
		catch (ErrnoException e)
		{
			if (e.errno == ENOENT || e.errno == ESRCH || e.errno == ENODEV)
				infof("scope holder attach skipped: %s", e.msg);
			else
				warningf("scope holder attach failed: %s", e.msg);
		}
		catch (Exception e)
			warningf("scope holder attach failed for %s pid %d: %s",
				registration.label, pid.processID, e.msg);
	}

	/// Called exactly once per requested terminate, when launchSettled first holds.
	private void deliverTerminate()
	{
		if (!childHandleLive)
			return;
		thawForEnd();
		if (execFailure_.isNull)
			signalTerminateTarget();
		if (closeAfterTerminate)
			closeInput();
	}

	private void signalTerminateTarget()
	{
		version (Posix)
		{
			Nullable!int bwrapTarget;
			version (linux)
				if (bwrapReportState == BwrapReportState.settled)
					bwrapTarget = bwrapChild;
			const sent = signalTree(ProcessSignal.terminate, bwrapTarget);
			terminationSignalSent_ |= sent;
			if (sent && !bwrapTarget.isNull)
				infof("signal SIGTERM to %s pid %s", registration.label, bwrapTarget.get);
		}
		else version (Windows)
			finishKill();
	}

	package(cydo.agent) void retire()
	{
		if (retiring)
			return;
		retiring = true;
		closeInput();
	}

}

/// Wraps a framed connection to trace-log logical messages passing through it.
/// Use `<` prefix for inbound messages and `>` for outbound messages.
class LoggingAdapter : ConnectionAdapter
{
	string name;

	this(IConnection next, string name)
	{
		super(next);
		this.name = name;
	}

	override void onReadData(Data data)
	{
		data.enter((scope contents) {
			tracef("[%s] < %s", name, cast(string)contents);
		});
		super.onReadData(data);
	}

	override void send(scope Data[] data, int priority)
	{
		foreach (ref datum; data)
			datum.enter((scope contents) {
				tracef("[%s] > %s", name, cast(string)contents);
			});
		super.send(data, priority);
	}
}

// The codec owns the stdout transport, but EOF must still complete process exit.
unittest
{
	import std.exception : assertThrown;
	import ae.net.asockets : socketManager;

	auto child = new AgentProcess(["sh", "-c", "exit 23"]);
	auto codec = child.attachJsonRpcCodec();
	static assert(!__traits(hasMember, typeof(codec), "handleDisconnect"));
	assertThrown!Exception(child.attachJsonRpcCodec());

	int[] statuses;
	child.onExit = (int status) { statuses ~= status; };
	socketManager.loop();

	assert(child.stdoutEOF, "stdout EOF must reach AgentProcess");
	assert(statuses == [23], "EOF and child exit must produce one onExit callback");
}

// A socket callback can queue more work after scheduling owner exit.
unittest
{
	import ae.sys.timing : mainTimer;

	string[] order;
	auto child = new AgentProcess(["sh", "-c", "exit 0"]);
	auto codec = child.attachJsonRpcCodec((string, DisconnectType) {
		order ~= "socket EOF";
		auto nextTimer = mainTimer.getNextEvent();
		scheduleOwnerExit({ order ~= "owner exit"; });
		assert(mainTimer.getNextEvent() == nextTimer,
			"The socket callback must leave the existing timer schedule intact");
		onNextTick(socketManager, {
			order ~= "tick";
			onNextTick(socketManager, { order ~= "nested tick"; });
		});
	});
	socketManager.loop();

	assert(order == ["socket EOF", "tick", "nested tick", "owner exit"]);
}

/// Capture the PID from spawn. AgentProcess starts each fixture in its own group.
version (unittest) package(cydo) final class FixtureProcessCleanup
{
	private int target;

	this() {}

	this(AgentProcess child, bool descendants = false)
	{
		capture(child, descendants);
	}

	void capture(AgentProcess child, bool descendants)
	{
		auto pid = child.processId.processID;
		target = descendants ? -pid : pid;
		if (!descendants)
		{
			auto onReaped = child.onReaped;
			child.onReaped = {
				target = 0;
				if (onReaped)
					onReaped();
			};
		}
	}

	void kill() nothrow
	{
		import core.sys.posix.signal : signalFixture = kill;

		if (target)
			signalFixture(target, SIGKILL);
	}
}

// Leave the survival marker only after the test has observed retirement.
version (unittest) package(cydo.agent) enum rpcChildSurvivalProbe =
	q"SH
	while ! test -f "$2"; do sleep 0.05; done
	touch "$1"
SH";

unittest
{
	import std.file : exists, write;
	import std.path : buildPath;

	auto scratch = TestDir("rpc");
	auto marker = buildPath(scratch.path, "marker");
	auto release = buildPath(scratch.path, "release");
	auto child = new AgentProcess(["sh", "-c",
		`trap 'exit 42' TERM; exec 1>&-;` ~ rpcChildSurvivalProbe, "test", marker, release]);
	auto fixture = new FixtureProcessCleanup(child, descendants: true);
	auto guard = HangGuard("JSON-RPC stdout EOF and child exit after retirement", &fixture.kill);
	scope (exit) guard.cancel();
	int disconnects;
	int[] statuses;
	bool aliveAtDisconnect;
	child.attachJsonRpcCodec((string, DisconnectType) {
		++disconnects;
		aliveAtDisconnect = !child.reaped;
		child.retire();
		if (!guard.fired())
			write(release, "");
	});
	child.onExit = (int status) { guard.cancel(); statuses ~= status; };
	child.closeInput();
	const disconnectedBeforeLoop = disconnects;
	socketManager.loop();

	guard.assertNotFired();
	assert(disconnectedBeforeLoop == 0 && disconnects == 1 && aliveAtDisconnect);
	assert(statuses == [0]);
	assert(exists(marker));
}

@("AgentProcess retirement closes stdin and lets the child finish")
unittest
{
	import std.file : exists, write;
	import std.path : buildPath;

	auto scratch = TestDir("ap");
	auto marker = buildPath(scratch.path, "child");
	auto release = buildPath(scratch.path, "release");
	auto child = new AgentProcess(["sh", "-c", q"SH
trap 'touch "$1.term"' TERM
echo ready
while IFS= read -r line; do :; done
echo stdin-eof
while ! test -f "$2"; do sleep 0.05; done
touch "$1.done"
SH", "test", marker, release]);
	auto fixture = new FixtureProcessCleanup(child, descendants: true);
	auto guard = HangGuard("stdin EOF and child exit after retirement", &fixture.kill);
	scope (exit) guard.cancel();
	int[] statuses;
	string[] output;
	child.onStdoutLine = (string line) {
		output ~= line;
		if (line == "ready")
			child.retire();
		if (line == "stdin-eof" && !guard.fired())
			write(release, "");
	};
	child.onExit = (int status) { guard.cancel(); statuses ~= status; };
	socketManager.loop();

	guard.assertNotFired();
	assert(output == ["ready", "stdin-eof"]);
	assert(statuses == [0]);
	assert(exists(marker ~ ".done") && !exists(marker ~ ".term"));
}

@("AgentProcess closeInput notifies synchronously without ending the process")
unittest
{
	auto child = new AgentProcess(["sh", "-c", "while IFS= read -r line; do :; done"]);
	auto cleanup = new FixtureProcessCleanup(child);
	auto guard = HangGuard("requested stdin close and child exit", &cleanup.kill);
	scope (exit) guard.cancel();
	scope (failure) cleanup.kill();

	int inputClosures;
	int endings;
	int[] statuses;
	child.onInputClosed = {
		assert(child.inputClosed && !child.reaped && endings == 0);
		++inputClosures;
	};
	child.onEnding = (ProcessEnding, string) { ++endings; };
	child.onExit = (int status) { statuses ~= status; guard.cancel(); };

	child.closeInput();
	assert(inputClosures == 1 && endings == 0 && !child.reaped);
	child.closeInput();
	assert(inputClosures == 1 && endings == 0);
	socketManager.loop();
	guard.assertNotFired();
	assert(child.reaped && inputClosures == 1 && endings == 1 && statuses == [0]);
}

version (unittest) package(cydo.agent) final class SignalLogger : Logger
{
	import std.algorithm : startsWith;
	import std.string : indexOf;
	import std.logger.core : LogLevel;
	string[] signals;
	string[] outbound;

	this() { super(LogLevel.trace); }

	override protected void writeLogMsg(ref LogEntry entry) @safe
	{
		if (entry.msg.startsWith("signal "))
			signals ~= entry.msg;
		else if (entry.logLevel == LogLevel.trace && entry.msg.startsWith("["))
		{
			enum marker = "] > ";
			auto pos = entry.msg.indexOf(marker);
			if (pos >= 0)
				outbound ~= entry.msg[pos + marker.length .. $];
		}
	}
}

version (unittest) package(cydo) final class DiagnosticTestLogger : Logger
{
	import std.logger.core : LogLevel;

	string[] messages;

	this(LogLevel level) { super(level); }

	override protected void writeLogMsg(ref LogEntry entry) @safe
	{
		if (entry.logLevel == logLevel)
			messages ~= entry.msg;
	}
}

version (linux)
@("Agent setup failure at any phase leaves no child, entry, wait or fd")
unittest
{
	import core.stdc.errno : EMFILE;
	import std.exception : collectException, ErrnoException;
	import std.format : format;
	import std.logger.core : LogLevel, stdThreadLocalLog;
	import std.process : ProcessException;
	import std.traits : EnumMembers;
	import ae.sys.process : pendingAsyncWaits, prepareAsyncWait;
	import cydo.foundation.testing : openDescriptorTargets;
	import std.algorithm : canFind, filter, startsWith;
	import std.array : array;
	import std.file : readText;

	string[] ownedTargets(string[] before)
	{
		// Only the operation under test runs between snapshots, synchronously on
		// this thread. GC finalizers can only close descriptors.
		return openDescriptorTargets().filter!(target =>
			(target.startsWith("pipe:[") || target.startsWith("socket:[")) && !before.canFind(target)).array;
	}

	{ auto reservation = prepareAsyncWait(); }
	enum childrenPath = "/proc/thread-self/children";
	const children = readText(childrenPath);

	auto previousLog = stdThreadLocalLog;
	scope (exit) stdThreadLocalLog = previousLog;
	auto log = new DiagnosticTestLogger(LogLevel.warning);
	stdThreadLocalLog = log;

	withAgentProcessRegistryForTest({
		void assertClean(string[] owned, string mode, SetupPhase phase)
		{
			assert(liveAgentProcesses().length == 0);
			assert(pendingAsyncWaits() == 0);
			auto remaining = openDescriptorTargets();
			foreach (target; owned)
				assert(!remaining.canFind(target),
					format("%s setup at %s leaked a descriptor targeting %s", mode, phase, target));
			socketManager.loop();
		}

		bool[SetupPhase] reached;
		foreach (sandboxed; [false, true])
		{
			foreach (target; [EnumMembers!SetupPhase])
			{
				const reportPhase = target == SetupPhase.execStatusPipe || target == SetupPhase.bwrapInfoPipe
					|| target == SetupPhase.execStatusReader || target == SetupPhase.bwrapReportReader;
				const allowSpawn = !sandboxed && reportPhase;
				auto fault = new ErrnoException("injected", EMFILE);
				auto before = openDescriptorTargets();
				string[] owned;
				AgentProcess.setupFaultForTest = (SetupPhase phase) {
					if (allowSpawn && phase == SetupPhase.spawning)
					{
						owned = ownedTargets(before);
						assert(owned.length == 6, format("Plain setup for %s must hold six stdio descriptors: %s",
							target, owned));
					}
					if (phase == target)
					{
						reached[phase] = true;
						owned = ownedTargets(before);
						// Three stdio pipes, with an extra dup of each until the parent ends close.
						size_t expected = 0;
						if (phase >= SetupPhase.pipesDuplicated)
							expected = phase == SetupPhase.pipesDuplicated ? 9 : 6;
						// Both ends of each sandbox report pipe are still held before spawn.
						if (sandboxed && phase > SetupPhase.execStatusPipe)
							expected += phase == SetupPhase.bwrapInfoPipe ? 2 : 4;
						assert(owned.length == expected, format(
							"sandboxed=%s phase=%s: expected %s owned descriptors, found %s",
							sandboxed, phase, expected, owned));
						throw fault;
					}
				};
				scope (exit) AgentProcess.setupFaultForTest = null;
				log.messages = null;

				auto failure = sandboxed
					? collectException(new AgentProcess(SandboxInitLaunch(
						["sh", "-c", "exit 0", "wrapper"], ["true"], Nullable!size_t(3)), logName: "sandbox probe"))
					: collectException(new AgentProcess(["sh", "-c", "exit 0"], logName: "plain probe"));
				if (allowSpawn)
				{
					assert(failure is null && owned.length != 0);
					socketManager.loop();
					assert(log.messages.length == 0);
				}
				else
				{
					assert(failure is fault, format("sandboxed=%s phase=%s: %s", sandboxed, target, failure));
					assert(log.messages == [format("agent process setup failed before spawn: %s purpose agent phase %s: std.exception.ErrnoException: injected (Too many open files)",
						sandboxed ? "sandbox probe" : "plain probe", target)], format("%s", log.messages));
				}
				assert(readText(childrenPath) == children);
				assertClean(owned, sandboxed ? "Sandboxed" : "Plain", target);
			}
		}
		foreach (phase; [EnumMembers!SetupPhase])
			assert(phase in reached, format("Setup phase %s was never reached", phase));

		log.messages = null;
		auto before = openDescriptorTargets();
		string[] owned;
		AgentProcess.setupFaultForTest = (SetupPhase phase) {
			if (phase == SetupPhase.spawning)
				owned = ownedTargets(before);
		};
		scope (exit) AgentProcess.setupFaultForTest = null;
		auto failure = collectException!ProcessException(
			new AgentProcess(["/nonexistent/cydo-spawn-probe"], logName: "spawn probe"));
		assert(failure !is null);
		assert(log.messages == [format("agent process setup failed before spawn: spawn probe purpose agent phase spawning: %s: %s",
			typeid(failure), failure.msg)], format("%s", log.messages));
		// Phobos can leave a zombie behind when exec fails.
		assert(owned.length == 6, format("Spawn probe must hold six stdio descriptors: %s", owned));
		assertClean(owned, "Spawn probe", SetupPhase.spawning);
	});
}

version (linux)
@("Sandbox setup pipe failures receive an AgentProcess diagnostic")
unittest
{
	import core.stdc.errno : EMFILE;
	import std.exception : collectException, ErrnoException;
	import std.logger.core : LogLevel, stdThreadLocalLog;

	auto previousLog = stdThreadLocalLog;
	scope (exit) stdThreadLocalLog = previousLog;
	auto log = new DiagnosticTestLogger(LogLevel.warning);
	stdThreadLocalLog = log;

	auto fault = new ErrnoException("Create exec status pipe", EMFILE);
	AgentProcess.setupFaultForTest = (SetupPhase phase) {
		if (phase == SetupPhase.execStatusPipe)
			throw fault;
	};
	scope (exit) AgentProcess.setupFaultForTest = null;

	auto failure = collectException!ErrnoException(
		new AgentProcess(SandboxInitLaunch([], ["true"]), logName: "fd-limit probe"));
	assert(failure is fault && failure.errno == EMFILE);
	assert(log.messages == ["agent process setup failed before spawn: fd-limit probe purpose agent phase execStatusPipe: std.exception.ErrnoException: Create exec status pipe (Too many open files)"]);
}

@("dupPipe reports EBADF and duplicates a valid pipe descriptor")
unittest
{
	import core.stdc.errno : EBADF;
	import core.sys.posix.fcntl : fcntl, FD_CLOEXEC, F_GETFD;
	import core.sys.posix.unistd : read, write;
	import std.algorithm : canFind;
	import std.exception : collectException, ErrnoException;

	auto failure = collectException!ErrnoException(dupPipe(-1, "stdout"));
	assert(failure !is null && failure.errno == EBADF && failure.msg.canFind("duplicate stdout pipe"));

	auto ends = pipe();
	auto copy = dupPipe(ends.readEnd.fileno, "stdout");
	scope (exit) assert(close(copy) == 0);
	assert(copy != ends.readEnd.fileno);
	const flags = fcntl(copy, F_GETFD);
	assert(flags >= 0 && (flags & FD_CLOEXEC) != 0);
	ends.readEnd.close();
	char sent = 'x';
	assert(write(ends.writeEnd.fileno, &sent, 1) == 1);
	char received;
	assert(read(copy, &received, 1) == 1 && received == sent);
}

version (linux)
@("OS process diagnostics describe running, zombie and reaped processes")
unittest
{
	import core.sys.posix.signal : siginfo_t;
	import core.sys.posix.sys.wait : waitid, idtype_t, WEXITED, WNOWAIT;
	import core.sys.posix.unistd : getpid, getppid, getpgrp;
	import std.format : format;
	import std.process : wait;

	assert(describeOsProcess(getpid()) == format("state R ppid %s pgrp %s", getppid(), getpgrp()));

	auto child = spawnProcess(["sh", "-c", "exit 0"]);
	auto childPid = child.processID;
	scope (exit) if (child.processID == childPid) wait(child);
	siginfo_t info;
	errnoEnforce(waitid(idtype_t.P_PID, childPid, &info, WEXITED | WNOWAIT) == 0, "waitid process probe");
	assert(describeOsProcess(childPid) == format("state Z ppid %s pgrp %s", getpid(), getpgrp()));
	assert(wait(child) == 0);
	assert(describeOsProcess(childPid) == "unavailable: No such file or directory");
}

@("AgentProcess Kill without a scope signals and reaps a TERM-resistant child")
unittest
{
	import std.format : format;
	import std.logger.core : stdThreadLocalLog;

	auto previousLog = stdThreadLocalLog;
	scope (exit) stdThreadLocalLog = previousLog;
	auto signalLog = new SignalLogger;
	stdThreadLocalLog = signalLog;

	auto child = new AgentProcess(["sh", "-c",
		"trap '' TERM; echo ready; exec sleep 600 </dev/null"]);
	auto expectedLog = format("signal SIGKILL to sh pid %s", child.processId.processID);
	int[] statuses;
	string[] output;
	auto fixture = new FixtureProcessCleanup(child);
	auto guard = HangGuard("SIGKILL reap of the TERM-resistant child", &fixture.kill);
	scope (exit) guard.cancel();
	child.onStdoutLine = (string line) {
		if (guard.fired())
			return;
		output ~= line;
		child.signalScopeKill();
		assert(child.kill());
	};
	child.onExit = (int status) {
		guard.cancel();
		statuses ~= status;
	};
	socketManager.loop();
	guard.assertNotFired();
	assert(output == ["ready"]);

	assert(signalLog.signals == [expectedLog]);
	assert(statuses == [-SIGKILL]);
}

@("AgentProcess sends SIGTERM once even after input is closed")
unittest
{
	import std.format : format;
	import std.logger.core : stdThreadLocalLog;

	auto previousLog = stdThreadLocalLog;
	scope (exit) stdThreadLocalLog = previousLog;
	auto signalLog = new SignalLogger;
	stdThreadLocalLog = signalLog;

	auto child = new AgentProcess(["sh", "-c",
		"trap 'exit 42' TERM; echo ready; while :; do :; done"]);
	auto expectedLog = format("signal SIGTERM to sh pid %s", child.processId.processID);
	auto fixture = new FixtureProcessCleanup(child);
	auto guard = HangGuard("child exit after one SIGTERM", &fixture.kill);
	scope (exit) guard.cancel();
	int[] exits;
	string[] output;
	child.onStdoutLine = (string line) {
		if (guard.fired())
			return;
		output ~= line;
		child.closeInput();
		child.terminate();
		child.terminate();
	};
	child.onExit = (int status) {
		guard.cancel();
		exits ~= status;
		child.terminate();
	};
	socketManager.loop();
	guard.assertNotFired();
	assert(output == ["ready"]);
	assert(exits == [42] && signalLog.signals == [expectedLog]);
}

version (linux)
@("Malformed bwrap reports fail fast")
unittest
{
	import std.exception : assertThrown;

	assertThrown!Exception(AgentProcess.parseBwrapChildPid("{"));
	assertThrown!Exception(AgentProcess.parseBwrapChildPid(`{"child-pid":0}`));
}

version (linux)
@("AgentProcess delivers SIGTERM only after the launch chain has exec'd")
unittest
{
	import std.algorithm : startsWith;
	import std.logger.core : stdThreadLocalLog;

	auto previousLog = stdThreadLocalLog;
	scope (exit) stdThreadLocalLog = previousLog;
	auto signalLog = new SignalLogger;
	stdThreadLocalLog = signalLog;
	enum wrapper = q"SH
mode=$1
shift
[[ $1 == --info-fd && $4 == sandbox-init && $5 == --exec-status-fd ]] || exit 1
info_fd=$2
status_fd=$6
shift 2

stage() {
	trap 'echo early-term; exit 9' TERM
	printf '{"child-pid": %s}\n' "$BASHPID" >&"$info_fd"
	exec {info_fd}>&-
	echo ready
	IFS= read -r line && [[ $line == go ]] || exit 2
	trap - TERM
	exec "$@"
}

if [[ $mode == exec-in-place ]]; then
	stage "$@"
fi
( stage "$@" ) 0<&0 &
child=$!
exec {info_fd}>&- {status_fd}>&-
wait "$child"
SH";

	import cydo.foundation.testing : assertSpawnPath;

	foreach (mode; ["exec-in-place", "fork"])
	{
		AgentProcess child;
		assertSpawnPath({
			child = new AgentProcess(SandboxInitLaunch(
				["bash", "-c", wrapper, "fake-bwrap", mode], ["sh", "-c", "while :; do :; done"],
				Nullable!size_t(4)), logName: mode);
		});
		auto fixture = new FixtureProcessCleanup(child, descendants: mode == "fork");
		auto guard = HangGuard(mode ~ " launch-chain exec and exit after deferred SIGTERM", &fixture.kill);
		scope (exit) guard.cancel();
		int[] exits;
		string[] output;
		bool heldThroughRequest;
		child.onStdoutLine = (string line) {
			if (guard.fired())
				return;
			output ~= line;
			if (line != "ready")
				return;
			child.terminate();
			child.terminate();
			child.closeInput();
			heldThroughRequest = !child.inputClosed && signalLog.signals.length == 0;
			if (heldThroughRequest)
				child.sendMessage("go");
		};
		child.onExit = (int status) {
			guard.cancel();
			exits ~= status;
			child.terminate();
		};
		socketManager.loop();
		guard.assertNotFired();
		assert(heldThroughRequest && output == ["ready"], mode ~ " saw SIGTERM before exec");
		assert(exits == [mode == "exec-in-place" ? -SIGTERM : 143]);
		assert(signalLog.signals.length == 1);
		assert(signalLog.signals[0].startsWith("signal SIGTERM to " ~ mode ~ " pid "));
		assert(child.registration.inputClosedAt != MonoTime.init);
		signalLog.signals = null;
	}
}

version (linux)
@("AgentProcess skips SIGTERM when exec fails")
unittest
{
	import core.stdc.errno : ENOENT;
	import std.logger.core : stdThreadLocalLog;

	auto previousLog = stdThreadLocalLog;
	scope (exit) stdThreadLocalLog = previousLog;
	auto signalLog = new SignalLogger;
	stdThreadLocalLog = signalLog;
	enum executable = "/nonexistent/cydo-agent";
	auto child = new AgentProcess(SandboxInitLaunch([], [executable]));
	int[] exits;
	child.onExit = (int status) { exits ~= status; };
	child.terminate();
	child.closeInput();
	socketManager.loop();
	assert(signalLog.signals.length == 0, "Sent SIGTERM to a failed launch");
	assert(exits == [127]);
	assert(child.execFailure.get == ExecFailure(executable, ENOENT));
}

version (linux)
@("AgentProcess traces raw stdout by default when labelled")
unittest
{
	import std.algorithm : canFind;
	import std.logger.core : LogLevel, stdThreadLocalLog;

	auto previousLog = stdThreadLocalLog;
	scope (exit) stdThreadLocalLog = previousLog;
	auto log = new DiagnosticTestLogger(LogLevel.trace);
	stdThreadLocalLog = log;

	auto child = new AgentProcess(["sh", "-c", "printf trace-probe"], noStdin: true,
		mode: FramingMode.raw, logName: "raw-trace-probe");
	socketManager.loop();

	assert(log.messages.canFind("[raw-trace-probe] < trace-probe"));
}

version (linux)
{
	version (unittest) private void checkSandboxInitExit(string[] command, int expectedStatus,
		Nullable!ExecFailure expectedFailure)
	{
		import std.exception : assertThrown;

		auto connectionCount = socketManager.size();
		import cydo.foundation.testing : assertSpawnPath;

		AgentProcess child;
		assertSpawnPath({ child = new AgentProcess(SandboxInitLaunch([], command)); });
		assertThrown!Exception(child.execFailure);

		int[] statuses;
		Nullable!ExecFailure failureAtExit;
		child.onExit = (int status) {
			statuses ~= status;
			failureAtExit = child.execFailure;
		};
		socketManager.loop();

		assert(statuses == [expectedStatus], "Expected exactly one exit callback");
		assert(failureAtExit == expectedFailure);
		assert(child.execFailure == expectedFailure);
		assert(socketManager.size() == connectionCount, "Agent launch leaked a connection");
	}

	unittest
	{
		import core.stdc.errno : ENOENT;

		enum executable = "/nonexistent/cydo-agent";
		checkSandboxInitExit([executable], 127, Nullable!ExecFailure(ExecFailure(executable, ENOENT)));
	}

	unittest
	{
		import core.stdc.errno : EACCES;
		import std.file : write;
		import std.path : buildPath;

		auto scratch = TestDir("ap");
		auto executable = buildPath(scratch.path, "non-executable");
		write(executable, "");

		checkSandboxInitExit([executable], 127, Nullable!ExecFailure(ExecFailure(executable, EACCES)));
	}

	unittest
	{
		checkSandboxInitExit(["/bin/sh", "-c", "exit 0"], 0, Nullable!ExecFailure.init);
	}

	unittest
	{
		checkSandboxInitExit(["/bin/sh", "-c", "exit 127"], 127, Nullable!ExecFailure.init);
	}

	@("Sandbox init finds the first wrapper on the server PATH")
	unittest
	{
		import std.exception : collectException;
		import std.process : ProcessException;

		enum missing = "cydo-missing-launch-wrapper";
		auto error = collectException!ProcessException(
			new AgentProcess(SandboxInitLaunch([missing], ["/bin/true"])));
		assert(error !is null && error.msg == "Executable file not found: " ~ missing);

		auto launch = SandboxInitLaunch(["sh", "-c", `exec "$@"`, "wrapper"], ["/bin/sh", "-c", "exit 0"]);
		launch.launcherEnv = ["PATH": "/nonexistent/cydo-child-path"];
		auto child = new AgentProcess(launch);
		int[] statuses;
		child.onExit = (int status) { statuses ~= status; };
		socketManager.loop();
		assert(statuses == [0], "The wrapper must be found on the server PATH");
	}

	unittest
	{
		import core.sys.posix.unistd : hostPipe = pipe;
		import std.algorithm : canFind, sort;
		import std.conv : to;
		import std.exception : errnoEnforce;
		import std.file : dirEntries, readLink, SpanMode;
		import std.path : baseName;

		int[2] unrelated;
		errnoEnforce(hostPipe(unrelated) == 0, "Create unrelated inheritable pipe");
		scope (exit)
		{
			close(unrelated[0]);
			close(unrelated[1]);
		}

		import std.socket : AddressFamily, Socket, SocketType;
		auto unrelatedSocket = new Socket(AddressFamily.INET, SocketType.STREAM);
		scope (exit) unrelatedSocket.close();

		auto unrelatedTargets = [
			readLink("/proc/self/fd/" ~ unrelated[0].to!string),
			readLink("/proc/self/fd/" ~ (cast(int) unrelatedSocket.handle).to!string),
		];

		// Pause both stages so their descriptor tables can be inspected before either exits.
		auto connectionCount = socketManager.size();
		import cydo.foundation.testing : assertSpawnPath;

		AgentProcess child;
		assertSpawnPath({
			child = new AgentProcess(SandboxInitLaunch(
				["/bin/sh", "-c", `echo wrapper; read -r release; exec "$@"`, "wrapper"],
				["/bin/sh", "-c", `echo "$$"; read -r release`]));
		});
		auto fixture = new FixtureProcessCleanup(child);
		auto guard = HangGuard("sandbox-init descriptor report and child exit", &fixture.kill);
		scope (exit) guard.cancel();
		auto pid = child.processId.processID.to!string;
		string[] reportedPids;
		string[] descriptors;
		string[] wrapperTargets;
		child.onStdoutLine = (string line) {
			if (guard.fired())
				return;
			scope (exit) child.sendMessage("release");
			if (line == "wrapper")
			{
				foreach (entry; dirEntries("/proc/" ~ pid ~ "/fd", SpanMode.shallow))
					wrapperTargets ~= readLink(entry.name);
				return;
			}
			reportedPids ~= line;
			foreach (entry; dirEntries("/proc/" ~ pid ~ "/fd", SpanMode.shallow))
				descriptors ~= entry.name.baseName;
		};
		int[] statuses;
		child.onExit = (int status) { guard.cancel(); statuses ~= status; };
		socketManager.loop();
		guard.assertNotFired();

		assert(statuses == [0]);
		assert(reportedPids == [pid], "sandbox-init must exec in place");
		assert(wrapperTargets.length != 0, "The first wrapper did not report readiness");
		foreach (target; unrelatedTargets)
			assert(!wrapperTargets.canFind(target), "The first wrapper inherited " ~ target);
		sort(descriptors);
		assert(descriptors == ["0", "1", "2"], "The agent inherited extra file descriptors");
		assert(socketManager.size() == connectionCount, "Agent launch leaked a connection");
	}
}

unittest
{
	import std.conv : to;
	import std.exception : collectException;

	auto child = new AgentProcess(["sh", "-c",
		"echo ready; while IFS= read -r line; do :; done; i=1; while test \"$i\" -le 50; do echo line$i; i=$((i + 1)); done; exit 3"]);
	auto fixture = new FixtureProcessCleanup(child);
	auto guard = HangGuard("remaining stdout and exit after stdin EOF", &fixture.kill);
	scope (exit) guard.cancel();
	string[] lines;
	bool allOutputBeforeExit = true;
	bool aliveAfterClose;
	bool rejectedLateWrite;
	bool exitedAtCallback;
	size_t linesAtExit;
	int[] statuses;
	child.onStdoutLine = (string line) {
		if (guard.fired())
			return;
		allOutputBeforeExit &= !child.exited;
		if (line == "ready")
		{
			child.closeInput();
			aliveAfterClose = !child.exited;
			auto error = collectException(child.sendMessage("too late"));
			rejectedLateWrite = error !is null && error.msg == "agent input is closed";
		}
		else
			lines ~= line;
	};
	child.onExit = (int status) {
		exitedAtCallback = child.exited;
		linesAtExit = lines.length;
		guard.cancel();
		statuses ~= status;
	};
	socketManager.loop();
	guard.assertNotFired();

	assert(allOutputBeforeExit && aliveAfterClose && rejectedLateWrite);
	assert(exitedAtCallback && linesAtExit == 50 && statuses == [3]);
	foreach (i, line; lines)
		assert(line == "line" ~ to!string(i + 1), line);
}

version (unittest) private enum holdDrainWriter = q"SH
exec 3<&0 4> "$2"
(
	exec 0<&3 3<&-
	while test -f "$1/hold"; do
		if test -f "$1/release"; then
			printf x >&4
			exit
		fi
		sleep 0.05
	done
) &
echo $!
SH";

unittest
{
	import core.sys.posix.signal : killPid = kill;
	import core.sys.posix.unistd : unlink;
	import core.sys.posix.sys.types : pid_t;
	import std.conv : to;
	import std.exception : collectException;
	import std.file : write;
	import std.path : buildPath;
	import std.string : toStringz;

	auto scratch = TestDir("ap");
	auto release = buildPath(scratch.path, "release");
	auto hold = buildPath(scratch.path, "hold");
	write(hold, "");
	auto holdName = hold.toStringz;
	pid_t descendant;
	AgentProcess child;
	auto fixture = new FixtureProcessCleanup;
	auto handshake = new FixtureExitHandshake("inherited pipe drain timeout and child exit", {
		unlink(holdName);
		fixture.kill();
	});
	scope (exit) handshake.dispose();
	// The leader exits while its descendant holds both read pipes.
	child = new AgentProcess(["sh", "-c", holdDrainWriter ~ "exit 7", "drain",
		scratch.path, handshake.ackPath]);
	fixture.capture(child, true);
	int publications;
	bool sawReapBeforePipeDrain, sawExit;
	child.onStateChanged = {
		++publications;
		sawReapBeforePipeDrain |= !child.canKill && !child.exited;
		sawExit |= child.exited;
	};
	bool aliveAtReport;
	bool validEnding;
	bool descendantAlive;
	ConnectionState writerAtExit;
	string[] disconnectReasons;
	int[] statuses;
	child.onStdoutLine = (string line) {
		if (handshake.fired())
			return;
		descendant = line.to!pid_t;
		aliveAtReport = !child.exited;
		child.attachJsonRpcCodec((string reason, DisconnectType) { disconnectReasons ~= reason; });
	};
	ProcessEnding[] endings;
	child.onEnding = (ProcessEnding cause, string reason) {
		validEnding = !child.exited && !child.stdoutEOF && child.inputClosed && !child.canKill;
		validEnding &= !child.kill();
		auto error = collectException(child.sendMessage("too late"));
		validEnding &= error !is null && error.msg == "agent input is closed";
		endings ~= cause;
	};
	child.onExit = (int status) {
		statuses ~= status;
		writerAtExit = child.duplex.writer.state;
		descendantAlive = descendant > 0 && killPid(descendant, 0) == 0;
		if (!handshake.fired() && descendantAlive)
			write(release, "");
		handshake.observedExit();
	};
	socketManager.loop();
	assert(publications >= 3 && sawReapBeforePipeDrain && sawExit);

	handshake.assertComplete();
	assert(aliveAtReport && validEnding && endings == [ProcessEnding.reaped]);
	assert(disconnectReasons == ["pipe drain after exit"]);
	assert(statuses == [7] && writerAtExit == ConnectionState.disconnected);
	assert(descendantAlive, "the descendant must survive the drain timeout");
}

@("AgentProcess Kill aborts a queued stdin write and bounds inherited pipe drain")
unittest
{
	import core.sys.posix.signal : killPid = kill;
	import core.sys.posix.unistd : unlink;
	import core.sys.posix.sys.types : pid_t;
	import std.array : replicate;
	import std.conv : to;
	import std.file : write;
	import std.path : buildPath;
	import std.string : toStringz;

	auto scratch = TestDir("ap");
	auto release = buildPath(scratch.path, "release");
	auto hold = buildPath(scratch.path, "hold");
	write(hold, "");
	auto holdName = hold.toStringz;
	pid_t descendant;
	AgentProcess child;
	auto fixture = new FixtureProcessCleanup;
	auto handshake = new FixtureExitHandshake("queued stdin abort, inherited pipe drain timeout and SIGKILL reap", {
		unlink(holdName);
		fixture.kill();
	});
	scope (exit) handshake.dispose();
	// The descendant holds all three pipes open without reading stdin.
	child = new AgentProcess(["sh", "-c", "trap '' TERM\n" ~ holdDrainWriter ~ "wait", "kill-drain",
		scratch.path, handshake.ackPath]);
	fixture.capture(child, true);
	string[] disconnectReasons;
	ConnectionState[] writerStatesAtDisconnect;
	ConnectionState[] writerStatesAtExit;
	int[] statuses;
	bool queued;
	bool descendantAlive;
	child.onStdoutLine = (string line) {
		if (handshake.fired())
			return;
		descendant = line.to!pid_t;
		child.attachJsonRpcCodec((string reason, DisconnectType) {
			disconnectReasons ~= reason;
			writerStatesAtDisconnect ~= child.duplex.writer.state;
		});
		child.sendMessage("x".replicate(1024 * 1024));
		child.closeInput();
		queued = child.duplex.writer.state == ConnectionState.disconnecting;
		child.kill();
	};
	child.onExit = (int status) {
		statuses ~= status;
		writerStatesAtExit ~= child.duplex.writer.state;
		descendantAlive = descendant > 0 && killPid(descendant, 0) == 0;
		if (!handshake.fired() && descendantAlive)
			write(release, "");
		handshake.observedExit();
	};
	socketManager.loop();

	handshake.assertComplete();
	assert(queued, "stdin must still have bytes queued when Kill is requested");
	assert(descendantAlive, "the descendant must still hold the pipes");
	assert(disconnectReasons == ["pipe drain after exit"]);
	assert(writerStatesAtDisconnect == [ConnectionState.disconnected],
		"stdin must be closed by reap before the stdout drain ends");
	assert(statuses == [-SIGKILL]);
	assert(writerStatesAtExit == [ConnectionState.disconnected]);
}

unittest
{
	import std.array : replicate;
	import std.conv : to;
	import std.file : write;
	import std.path : buildPath;

	enum bytes = 1024 * 1024;
	auto scratch = TestDir("ap");
	auto release = buildPath(scratch.path, "release");
	auto child = new AgentProcess(["sh", "-c",
		`echo ready; while ! test -f "$1"; do sleep 0.05; done; wc -c`, "queued-write", release]);
	string[] output;
	int[] exits;
	ProcessEnding[] endings;
	bool validEnding;
	bool queued;
	child.onEnding = (ProcessEnding cause, string reason) {
		validEnding = !child.exited && reason != "closing stdin";
		endings ~= cause;
	};
	auto fixture = new FixtureProcessCleanup(child, descendants: true);
	auto guard = HangGuard("queued stdin write and byte-count exit", &fixture.kill);
	scope (exit) guard.cancel();
	size_t endingsAtExit;
	child.onStdoutLine = (string line) {
		if (guard.fired())
			return;
		if (line == "ready")
		{
			child.sendMessage("x".replicate(bytes));
			child.closeInput();
			queued = child.inputClosed && child.duplex.writer.state == ConnectionState.disconnecting;
			if (queued)
				write(release, "");
		}
		else
			output ~= line;
	};
	child.onExit = (int status) {
		endingsAtExit = endings.length;
		guard.cancel();
		exits ~= status;
	};
	socketManager.loop();
	guard.assertNotFired();
	assert(queued && validEnding && endingsAtExit == 1 && endings.length == 1);
	assert(exits == [0] && output.length == 1);
	assert(output[0].to!int == bytes + 1);
}

unittest
{
	enum bytes = 96 * 1024;
	auto child = new AgentProcess(["sh", "-c", "head -c 98304 /dev/zero >&2"],
		noStdin: true, rawStderr: true);
	size_t received;
	size_t chunks;
	int[] statuses;
	child.onStderrLine = (string chunk) {
		received += chunk.length;
		++chunks;
	};
	child.onExit = (int status) { statuses ~= status; };
	socketManager.loop();
	assert(received == bytes && chunks > 1 && statuses == [0]);
}

@("AgentProcess reports transport loss once across writer and reader failures")
unittest
{
	auto child = new AgentProcess(["sh", "-c", "echo ready; cat >/dev/null; exit 23"]);
	auto fixture = new FixtureProcessCleanup(child, descendants: true);
	auto guard = HangGuard("transport loss and child exit", &fixture.kill);
	scope (exit) guard.cancel();
	string[] losses;
	int[] exits;
	bool writerNotifiedBeforeReader;
	bool readerDisconnectedBeforeReap;
	bool validEnding;
	bool repeatedEnding;
	size_t lossesAtExit;
	string[] output;
	child.onEnding = (ProcessEnding cause, string reason) {
		if (guard.fired())
			return;
		validEnding = cause == ProcessEnding.transportLost && !child.exited;
		losses ~= reason;
		child.onEnding = (ProcessEnding second, string detail) {
			repeatedEnding = true;
		};
	};
	child.onStdoutLine = (string line) {
		if (guard.fired())
			return;
		output ~= line;
		child.duplex.writer.forceClose("stdin pipe failed");
		writerNotifiedBeforeReader = losses == ["stdin pipe failed"] && !child.stdoutEOF;
		child.stdoutLines.disconnect("stdout pipe failed", DisconnectType.error);
		readerDisconnectedBeforeReap = child.stdoutEOF && !child.reaped;
	};
	child.onExit = (int status) {
		lossesAtExit = losses.length;
		guard.cancel();
		exits ~= status;
	};
	socketManager.loop();
	guard.assertNotFired();

	assert(output == ["ready"] && validEnding && !repeatedEnding && lossesAtExit == 1);
	assert(writerNotifiedBeforeReader && readerDisconnectedBeforeReap);
	assert(exits == [23]);
	assert(losses == ["stdin pipe failed"]);
}

@("AgentProcess stdout loss wins over a later writer error")
unittest
{
	import std.exception : collectException;
	import std.file : mkdir, rmdirRecurse, tempDir, write;
	import std.path : buildPath;
	import std.uuid : randomUUID;

	auto scratch = TestDir("ap");
	auto root = scratch.path;
	auto release = buildPath(root, "release");
	auto child = new AgentProcess(["sh", "-c",
		`trap 'exit 42' TERM; echo ready; while ! test -f "$1"; do sleep 0.05; done; exit 23`,
		"eof-first", release]);
	auto fixture = new FixtureProcessCleanup(child, descendants: true);
	auto guard = HangGuard("stdout loss, rejected write and child exit", &fixture.kill);
	scope (exit) guard.cancel();
	ProcessEnding[] endings;
	int[] exits;
	ProcessEnding[] endingsAtExit;
	bool stdoutLossFirst, writerErrorSuppressed, validEnding;
	string[] output;
	child.onStdoutLine = (string line) {
		if (guard.fired())
			return;
		output ~= line;
		child.stdoutLines.disconnect("stdout lost", DisconnectType.error);
		stdoutLossFirst = endings == [ProcessEnding.transportLost] && !child.reaped;
		child.onStdinDisconnect("Broken pipe", DisconnectType.error);
		writerErrorSuppressed = endings == [ProcessEnding.transportLost];
		write(release, "");
	};
	child.onEnding = (ProcessEnding cause, string reason) {
		if (guard.fired())
			return;
		validEnding = !child.reaped && child.inputClosed && reason == "stdout lost";
		auto error = collectException(child.sendMessage("too late"));
		validEnding &= error !is null && error.msg == "agent input is closed";
		endings ~= cause;
	};
	child.onExit = (int status) {
		endingsAtExit = endings;
		guard.cancel();
		exits ~= status;
	};
	socketManager.loop();
	guard.assertNotFired();
	assert(output == ["ready"] && stdoutLossFirst && writerErrorSuppressed && validEnding);
	assert(endingsAtExit == [ProcessEnding.transportLost] && endings == endingsAtExit && exits == [23]);
}

@("AgentProcess graceful close suppresses a later flush error")
unittest
{
	import ae.sys.timing : setInterval;
	import core.sys.posix.signal : signal, SIGPIPE, SIG_IGN;
	import core.time : msecs;
	import std.array : replicate;
	import std.file : mkdir, rmdirRecurse, tempDir, write;
	import std.path : buildPath;
	import std.uuid : randomUUID;

	auto scratch = TestDir("ap");
	auto root = scratch.path;
	auto breakInput = buildPath(root, "break-input");
	auto releaseStdout = buildPath(root, "release-stdout");
	auto releaseExit = buildPath(root, "release-exit");
	auto previous = signal(SIGPIPE, SIG_IGN);
	scope (exit) signal(SIGPIPE, previous);

	auto child = new AgentProcess(["sh", "-c", q"SCRIPT
trap 'exit 42' TERM
echo ready
while ! test -f "$1"; do sleep 0.05; done
exec 0<&-
echo "stdin closed" >&2
while ! test -f "$2"; do sleep 0.05; done
exec 1>&-
while ! test -f "$3"; do sleep 0.05; done
exit 23
SCRIPT", "flush-loss", breakInput, releaseStdout, releaseExit]);
	TimerTask poll;
	auto fixture = new FixtureProcessCleanup(child, descendants: true);
	auto guard = HangGuard("failed flush, stdout loss and child exit", {
		if (poll !is null && poll.isWaiting)
			poll.cancel();
		fixture.kill();
	});
	scope (exit) guard.cancel();
	scope (exit) if (poll !is null && poll.isWaiting) poll.cancel();
	ProcessEnding[] endings;
	int[] exits;
	bool queuedGracefulClose, failedFlush, validEnding;
	string[] stdout, stderr;
	ProcessEnding[] endingsAtExit;
	child.onStdoutLine = (string line) {
		if (guard.fired())
			return;
		stdout ~= line;
		child.sendMessage("x".replicate(1024 * 1024));
		child.closeInput();
		queuedGracefulClose = endings.length == 0 && child.duplex.writer.state == ConnectionState.disconnecting;
		write(breakInput, "");
	};
	child.onStderrLine = (string line) {
		if (guard.fired())
			return;
		stderr ~= line;
		if (line != "stdin closed" || poll !is null)
			return;
		poll = setInterval({
			if (child.duplex.writer.state != ConnectionState.disconnected)
				return;
			poll.cancel();
			failedFlush = !child.stdoutEOF && !child.reaped && endings.length == 0;
			write(releaseStdout, "");
		}, 10.msecs);
	};
	child.onEnding = (ProcessEnding cause, string reason) {
		if (guard.fired())
			return;
		validEnding = failedFlush && !child.reaped && cause == ProcessEnding.transportLost;
		endings ~= cause;
		write(releaseExit, "");
	};
	child.onExit = (int status) {
		endingsAtExit = endings;
		if (poll !is null && poll.isWaiting)
			poll.cancel();
		guard.cancel();
		exits ~= status;
	};
	socketManager.loop();
	guard.assertNotFired();
	assert(stdout == ["ready"] && stderr == ["stdin closed"] && queuedGracefulClose && validEnding);
	assert(endingsAtExit == [ProcessEnding.transportLost] && endings == endingsAtExit && exits == [23]);
}

@("The agent registry drains only after the last child exits")
unittest
{
	import std.exception : collectException;

	withAgentProcessRegistryForTest({
		auto first = new AgentProcess(["cat"], logName: "first agent");
		auto last = new AgentProcess(["cat"]);
		auto initialEntries = liveAgentProcesses();
		auto firstPid = first.processId.processID;
		LiveAgentProcess entry;
		foreach (candidate; initialEntries)
			if (candidate.pid == firstPid)
				entry = candidate;
		auto registeredFirst = entry.pid == firstPid && entry.label == "first agent";
		auto inputOpenInitially = entry.inputClosedAt == MonoTime.init;

		bool drained;
		bool firstExited;
		bool lastExited;
		bool firstExitInOrder, lastExitInOrder;
		int[] statuses;
		auto firstFixture = new FixtureProcessCleanup(first);
		auto lastFixture = new FixtureProcessCleanup(last);
		auto guard = HangGuard("last child exit and agent registry drain", {
			firstFixture.kill();
			lastFixture.kill();
		});
		scope (exit) guard.cancel();
		void cancelAfterDrain()
		{
			if (firstExited && lastExited && drained)
				guard.cancel();
		}
		first.onExit = (int status) {
			statuses ~= status;
			auto remaining = liveAgentProcesses();
			firstExitInOrder = remaining.length == 1 && remaining[0].pid == last.processId.processID && !drained;
			firstExited = true;
			if (!guard.fired())
				last.closeInput();
			cancelAfterDrain();
		};
		last.onExit = (int status) {
			statuses ~= status;
			lastExitInOrder = firstExited && liveAgentProcesses().length == 0;
			lastExited = true;
			cancelAfterDrain();
		};

		closeAgentProcesses().then({
			drained = true;
			cancelAfterDrain();
		});
		auto drainedBeforeExit = drained;
		auto error = collectException(new AgentProcess(["true"]));
		first.closeInput();
		foreach (candidate; liveAgentProcesses())
			if (candidate.pid == firstPid)
				entry = candidate;
		auto inputClosedBeforeExit = entry.inputClosedAt != MonoTime.init;
		socketManager.loop();
		guard.assertNotFired();
		assert(initialEntries.length == 2 && registeredFirst && inputOpenInitially);
		assert(!drainedBeforeExit && inputClosedBeforeExit);
		assert(error !is null && error.msg == "agent spawn during shutdown");
		assert(drained && statuses == [0, 0] && firstExitInOrder && lastExitInOrder);
	});
}

@("AgentProcess starts the child in its own session and reaps it")
unittest
{
	import core.sys.posix.unistd : getsid;

	// Keep the child alive until its session has been observed.
	auto child = new AgentProcess(["cat"]);
	auto childPid = child.processId.processID;
	auto childSession = getsid(childPid);
	auto parentSession = getsid(0);

	int[] statuses;
	auto fixture = new FixtureProcessCleanup(child);
	auto guard = HangGuard("child session observation and reap", &fixture.kill);
	scope (exit) guard.cancel();
	child.onExit = (int status) {
		guard.cancel();
		statuses ~= status;
	};
	child.closeInput();
	socketManager.loop();

	guard.assertNotFired();
	assert(statuses == [0], "The child must be reaped with a successful exit");
	assert(parentSession > 0, "Unable to read the parent session ID");
	assert(childSession == childPid, "The child must lead its own session");
	assert(childSession != parentSession, "The child must leave the parent session");
}

version (linux)
@("Agent launch continues when its memory scope cannot be verified")
unittest
{
	import std.algorithm : startsWith;
	import std.logger.core : LogLevel, stdThreadLocalLog;

	auto previousLog = stdThreadLocalLog;
	scope (exit) stdThreadLocalLog = previousLog;
	auto log = new DiagnosticTestLogger(LogLevel.warning);
	stdThreadLocalLog = log;
	withAgentProcessRegistryForTest({
		auto launch = SandboxInitLaunch([], ["/bin/sh", "-c", "echo ready; read -r release; exit 23"]);
		launch.memoryScopeSlice = "cydo_test.slice";
		auto child = new AgentProcess(launch, logName: "unscoped agent");
		auto fixture = new FixtureProcessCleanup(child);
		auto guard = HangGuard("unscoped agent exit and registry drain", &fixture.kill);
		scope (exit) guard.cancel();
		string[] output;
		int[] statuses;
		bool drained;
		child.onStdoutLine = (string line) {
			output ~= line;
			child.sendMessage("release");
		};
		child.onExit = (int status) {
			statuses ~= status;
			closeAgentProcesses().then({
				drained = true;
				guard.cancel();
			}).ignoreResult();
		};
		socketManager.loop();
		guard.assertNotFired();
		assert(output == ["ready"] && statuses == [23]);
		assert(child.memoryKill.isNull && drained && liveAgentProcesses().length == 0);
		assert(log.messages.length == 1
			&& log.messages[0].startsWith("scope holder attach failed for unscoped agent pid"));
	});
}

version (linux) version (unittest) package(cydo.agent)
void attachMemoryScopeFixture(AgentProcess child, string root, string path,
	void delegate() onAttached = null)
{
	import cydo.runtime.launch.scope_holder : attachScopeHolderFixture;
	void attach()
	{
		assert(child.scopeHolder is null);
		child.scopeHolder = attachScopeHolderFixture(root, path);
		if (onAttached !is null)
			onAttached();
	}

	if (child.launchSettled)
		attach();
	else
	{
		assert(onAttached !is null && child.onLaunchSettledForTest is null);
		child.onLaunchSettledForTest = &attach;
	}
}

@("AgentProcess reports raw stdout closure once before exit")
unittest
{
	import std.file : write;
	import std.path : buildPath;

	foreach (mode; ["eof first", "reap first", "drain timer"])
	{
		auto scratch = TestDir("ap");
		auto release = buildPath(scratch.path, "release");
		auto handshake = new FixtureExitHandshake("raw stdout closure and child exit", { write(release, ""); });
		scope (exit) handshake.dispose();
		enum waitForRelease = `while ! test -f "$1"; do :; done; printf x > "$2"`;
		auto script = mode == "eof first"
			? "exec 1>&-; " ~ waitForRelease ~ "; exit 23"
			: "(" ~ waitForRelease ~ ") & exit 23";
		auto child = new AgentProcess(["sh", "-c", script, mode, release, handshake.ackPath]);
		string[] order;
		child.onStdoutClosed = { order ~= "stdout"; };
		child.onEnding = (ProcessEnding cause, string reason) {
			order ~= (cause == ProcessEnding.reaped ? "reap ending" : "transport ending");
			if (mode != "drain timer")
				write(release, "");
		};
		child.onExit = (int status) {
			assert(status == 23);
			order ~= "exit";
			write(release, "");
			handshake.observedExit();
		};
		socketManager.loop();
		handshake.assertComplete();
		assert(order == (mode == "eof first"
			? ["stdout", "transport ending", "exit"]
			: ["reap ending", "stdout", "exit"]), mode);
	}
}

version (linux)
@("Forced shutdown thaws after a failed scope Kill and signals both leaders")
unittest
{
	import std.file : mkdir, readText, write;

	auto scratch = TestDir("agent-force-kill");
	enum path = "/run-test.scope";
	auto dir = scratch.path ~ path;
	mkdir(dir);
	mkdir(dir ~ "/cgroup.kill");
	auto freezer = dir ~ "/cgroup.freeze";
	write(freezer, "0");
	write(dir ~ "/cgroup.procs", "");
	write(dir ~ "/memory.events.local", "oom 0\noom_kill 0\n");

	withAgentProcessRegistryForTest({
		auto a = new AgentProcess(["sh", "-ec", "read command"]);
		auto b = new AgentProcess(["sh", "-ec", "read command"]);
		auto cleanupA = new FixtureProcessCleanup(a);
		auto cleanupB = new FixtureProcessCleanup(b);
		auto guard = HangGuard("force Kill after a scope write fails", {
			cleanupA.kill();
			cleanupB.kill();
		});
		scope (exit) guard.cancel();

		// Choose the first process in the registry traversal to force a subsequent attempt.
		auto children = agentProcesses.processes.values;
		auto scoped = children[0];
		attachMemoryScopeFixture(scoped, scratch.path, path);
		scoped.setFrozen(true);
		assert(scoped.frozen && readText(freezer) == "1");
		string freezerAtRelease;
		scoped.scopeHolder.beforeRelease = { freezerAtRelease = readText(freezer); };
		int[] statuses;
		AgentProcess[] signalled;
		void observe(AgentProcess child)
		{
			child.beforeSignal = (signal) {
				assert(signal == SIGKILL);
				signalled ~= child;
			};
			child.onExit = (status) {
				statuses ~= status;
				if (statuses.length == children.length)
					guard.cancel();
			};
		}
		observe(a);
		observe(b);
		killAllAgentProcesses();
		socketManager.loop();
		guard.assertNotFired();
		assert(signalled == children && statuses == [-SIGKILL, -SIGKILL]);
		assert(scoped.scopeHolder is null && !scoped.frozen);
		assert(freezerAtRelease == "0", "Forced shutdown must thaw before releasing the holder");
		assert(readText(freezer) == "0");
	});
}

version (linux)
@("Agent signals skip children waited on before their exit callback")
unittest
{
	import core.sys.posix.signal : siginfo_t;
	import core.sys.posix.sys.wait : waitid, idtype_t, WEXITED, WNOWAIT;
	import std.exception : collectException;

	union WaitInfo
	{
		siginfo_t info;
		ubyte[128] storage;
	}

	foreach (terminate; [false, true])
	{
		withAgentProcessRegistryForTest({
			auto a = new AgentProcess(["sh", "-c", "exit 0"], noStdin: true);
			auto b = new AgentProcess(["sh", "-c", "exit 0"], noStdin: true);
			// Both children must be waitable when the next reaper scan runs.
			foreach (child; [a, b])
			{
				WaitInfo result;
				errnoEnforce(waitid(idtype_t.P_PID, child.processId.processID,
					&result.info, WEXITED | WNOWAIT) == 0, "waitid without collecting agent");
			}

			int[] statuses;
			bool[] skipped;
			Exception signalFailure;
			void signalPeer(AgentProcess peer)
			{
				// Drain both children even when signaling fails, so the registry
				// check cannot mask the signal exception.
				auto failure = collectException({
					if (terminate)
					{
						peer.terminate();
						skipped ~= !peer.terminateRequested;
					}
					else
						skipped ~= !peer.kill();
				}());
				if (failure !is null)
					signalFailure = failure;
			}

			a.onReaped = { signalPeer(b); };
			b.onReaped = { signalPeer(a); };
			a.onExit = (int status) { statuses ~= status; };
			b.onExit = (int status) { statuses ~= status; };
			socketManager.loop();
			assert(statuses == [0, 0]);
			assert(liveAgentProcesses().length == 0);
			if (signalFailure !is null)
				throw signalFailure;
			assert(skipped == [true, true]);
		});
	}
}

version (linux)
@("AgentProcess thaws before closing or signaling and tolerates a vanished scope")
unittest
{
	import core.time : msecs;
	import std.file : mkdir, readText, rmdirRecurse, write;

	foreach (mode; ["close input", "terminate", "external exit", "scope vanished"])
	{
		auto scratch = TestDir("agent-freezer");
		enum path = "/run-test.scope";
		auto dir = scratch.path ~ path;
		mkdir(dir);
		write(dir ~ "/memory.events.local", "oom 0\noom_kill 0\n");
		write(dir ~ "/cgroup.procs", "");
		auto freezer = dir ~ "/cgroup.freeze";
		write(freezer, "0");

		auto child = new AgentProcess(["sh", "-c", mode == "close input"
			? "IFS= read -r line; echo closed; exit 0"
			: "echo ready; exec sleep 600"]);
		auto cleanup = new FixtureProcessCleanup(child);
		auto guard = HangGuard("termination of agent with fixture scope", &cleanup.kill);
		scope (exit) guard.cancel();
		bool froze, released;
		string[] lines;
		child.onStdoutLine = (string line) { lines ~= line; };
		child.beforeInputClose = { assert(readText(freezer) == "0"); };
		string atRelease;
		string[] atSignal;
		child.beforeSignal = (int signal) {
			assert(signal == (mode == "terminate" ? SIGTERM : SIGKILL));
			atSignal ~= readText(freezer);
		};
		int[] statuses;
		attachMemoryScopeFixture(child, scratch.path, path, {
			child.setFrozen(true);
			froze = readText(freezer) == "1";
			child.scopeHolder.beforeRelease = {
				if (mode != "scope vanished")
					atRelease = readText(freezer);
				released = true;
			};
			switch (mode)
			{
				case "close input": child.closeInput(); break;
				case "terminate": child.terminate(); break;
				case "scope vanished":
					rmdirRecurse(dir);
					goto case "external exit";
				case "external exit":
					killProcess(child.processId, SIGKILL);
					void resumeAfterReap()
					{
						if (child.reaped)
							child.setFrozen(false);
						else
							setTimeout(&resumeAfterReap, 10.msecs);
					}
					resumeAfterReap();
					break;
				default: assert(0);
			}
		});
		child.onExit = (int status) {
			statuses ~= status;
			guard.cancel();
		};
		socketManager.loop();
		guard.assertNotFired();
		assert(froze && released && (mode == "scope vanished" || atRelease == "0"), mode);
		assert(atSignal == (mode == "terminate" ? ["0"] : []), mode);
		assert(statuses == [mode == "close input" ? 0 : mode == "terminate" ? -SIGTERM : -SIGKILL], mode);
		if (mode == "close input")
			assert(lines == ["closed"]);
		assert(liveAgentProcesses().length == 0);
	}
}


version (linux)
@("AgentProcess kills its scope and drains output without thawing or attributing OOM")
unittest
{
	import core.time : msecs;
	import std.file : exists, mkdir, readText, write;

	foreach (paused; [false, true])
	{
		auto scratch = TestDir("agent-scope-kill");
		enum path = "/run-test.scope";
		auto dir = scratch.path ~ path;
		mkdir(dir);
		auto freezer = dir ~ "/cgroup.freeze";
		auto killer = dir ~ "/cgroup.kill";
		auto events = dir ~ "/memory.events.local";
		auto written = scratch.path ~ "/written";
		write(freezer, "0");
		write(killer, "0");
		write(events, "oom 0\noom_kill 0\n");
		write(dir ~ "/cgroup.procs", "");

		auto child = new AgentProcess(["sh", "-ec",
			`read command; echo output; touch "$1"; exec sleep 600`, "test", written]);
		auto cleanup = new FixtureProcessCleanup(child);
		auto guard = HangGuard("scope kill", &cleanup.kill);
		scope (exit) guard.cancel();

		string[] output;
		int[] statuses;
		int scopeWrites;
		child.onStdoutLine = (line) { output ~= line; };
		child.beforeSignal = (int) { assert(0, "Scoped Kill signalled the leader directly"); };
		child.onExit = (status) {
			assert(output == ["output"]);
			statuses ~= status;
			guard.cancel();
		};

		void killWhenWritten()
		{
			if (guard.fired())
				return;
			if (!exists(written))
			{
				setTimeout(&killWhenWritten, 10.msecs);
				return;
			}
			if (paused)
				assert(output.length == 0 && child.frozen);
			child.signalScopeKill();
			assert(scopeWrites == 1);
			assert(child.kill());
		}

		attachMemoryScopeFixture(child, scratch.path, path, {
			if (paused)
				child.setFrozen(true);
			child.scopeHolder.afterKill = {
				++scopeWrites;
				assert(readText(killer) == "1");
				assert(readText(freezer) == (paused ? "1" : "0"));
				assert(child.frozen == paused);
				// A counter increase would normally attribute this SIGKILL to OOM.
				write(events, "oom 1\noom_kill 1\n");
				killProcess(child.processId, SIGKILL);
			};
			child.sendMessage("write");
			killWhenWritten();
		});
		socketManager.loop();
		guard.assertNotFired();
		assert(statuses == [-SIGKILL] && child.memoryKill.isNull && !child.frozen);
		assert(readText(freezer) == (paused ? "1" : "0"));
		assert(scopeWrites == 1 && liveAgentProcesses().length == 0);
	}
}

version (linux)
@("AgentProcess Kill and terminate release a held reap with the original exit status")
unittest
{
	import std.file : mkdir, readText, write;

	foreach (terminate; [false, true])
	{
		auto scratch = TestDir("agent-scope-kill-reaped");
		enum path = "/run-test.scope";
		auto dir = scratch.path ~ path;
		mkdir(dir);
		write(dir ~ "/cgroup.freeze", "0");
		write(dir ~ "/cgroup.kill", "0");
		write(dir ~ "/memory.events.local", "oom 0\noom_kill 0\n");
		write(dir ~ "/cgroup.procs", "");

		auto child = new AgentProcess(["sh", "-ec", "read command; echo held; exit 23"]);
		auto cleanup = new FixtureProcessCleanup(child);
		auto guard = HangGuard("Stop after held reap", {
			cleanup.kill();
			if (child.frozen)
				child.setFrozen(false);
		});
		scope (exit) guard.cancel();

		string[] output;
		int[] statuses;
		child.onStdoutLine = (line) { output ~= line; };
		child.onHeldReaped = {
			assert(child.frozen && !child.canKill && output.length == 0);
			if (terminate)
				child.terminate();
			else
			{
				child.signalScopeKill();
				child.kill();
			}
		};
		child.onExit = (status) {
			assert(output == ["held"]);
			statuses ~= status;
			guard.cancel();
		};
		attachMemoryScopeFixture(child, scratch.path, path, {
			child.setFrozen(true);
			child.sendMessage("exit");
		});
		socketManager.loop();
		guard.assertNotFired();
		assert(statuses == [23] && !child.frozen);
		assert(readText(dir ~ "/cgroup.kill") == "0");
	}
}

version (linux)
@("A failed scope Kill leaves the read hold intact")
unittest
{
	import std.exception : assertThrown, ErrnoException;
	import std.file : mkdir, readText, write;

	auto scratch = TestDir("agent-scope-kill-failure");
	enum path = "/run-test.scope";
	auto dir = scratch.path ~ path;
	mkdir(dir);
	write(dir ~ "/cgroup.freeze", "0");
	mkdir(dir ~ "/cgroup.kill");
	write(dir ~ "/memory.events.local", "oom 0\noom_kill 0\n");
	write(dir ~ "/cgroup.procs", "");

	auto child = new AgentProcess(["sh", "-ec", "read command; echo held; exit 23"]);
	auto cleanup = new FixtureProcessCleanup(child);
	auto guard = HangGuard("failed scope Kill", &cleanup.kill);
	scope (exit) guard.cancel();

	string[] output;
	int[] statuses;
	child.onStdoutLine = (line) { output ~= line; };
	child.onHeldReaped = {
		assert(child.frozen && output.length == 0);
		child.setFrozen(false);
	};
	child.onExit = (status) {
		assert(output == ["held"]);
		statuses ~= status;
		guard.cancel();
	};
	attachMemoryScopeFixture(child, scratch.path, path, {
		child.setFrozen(true);
		assertThrown!ErrnoException(child.signalScopeKill());
		assert(child.frozen && !child.scopeKilled);
		assert(readText(dir ~ "/cgroup.freeze") == "1");
		child.sendMessage("exit");
	});
	socketManager.loop();
	guard.assertNotFired();
	assert(statuses == [23]);
}

@("AgentProcess holds stdout and stderr until release and drains before reporting a held reap")
unittest
{
	import core.time : msecs;
	import std.file : exists;
	import std.path : buildPath;

	foreach (exitHeld; [false, true])
	{
		auto scratch = TestDir("agent-read-hold");
		auto written = buildPath(scratch.path, "written");
		auto child = new AgentProcess(["sh", "-c", q"SH
			printf 'ready\npart'
			IFS= read -r command
			printf 'ial\nsecond\n'
			printf 'error one\nerror two\n' >&2
			touch "$1"
			if test "$command" = wait; then IFS= read -r command; fi
			exit 23
SH", "test", written]);
		auto cleanup = new FixtureProcessCleanup(child);
		auto guard = HangGuard("held child output and exit", &cleanup.kill);
		scope (exit) guard.cancel();

		string[] stdout, stderr, callbacks;
		int[] statuses;
		void releaseWhenWritten()
		{
			if (guard.fired())
			{
				child.releaseReads();
				return;
			}
			if (!exists(written) || (exitHeld && !child.reaped))
			{
				setTimeout(&releaseWhenWritten, 10.msecs);
				return;
			}
			// Give the event loop a chance to deliver any enabled read or EOF.
			setTimeout({
				assert(stdout == ["ready"] && stderr.length == 0);
				assert(callbacks.length == 0 && child.pipeDrainTimer is null);
				child.releaseReads();
			}, 50.msecs);
		}

		child.onStdoutLine = (string line) {
			stdout ~= line;
			if (line == "ready")
			{
				child.holdReads();
				child.sendMessage(exitHeld ? "exit" : "wait");
				releaseWhenWritten();
			}
			else if (!exitHeld && line == "second")
				child.closeInput();
		};
		child.onStderrLine = (string line) { stderr ~= line; };
		auto cleanupReaped = child.onReaped;
		child.onReaped = {
			cleanupReaped();
			callbacks ~= "reaped";
		};
		child.onEnding = (ProcessEnding cause, string) {
			if (exitHeld)
			{
				assert(cause == ProcessEnding.reaped);
				assert(stdout == ["ready", "partial", "second"]);
				assert(stderr == ["error one", "error two"]);
			}
			callbacks ~= "ending";
		};
		child.onExit = (int status) {
			callbacks ~= "exit";
			statuses ~= status;
			guard.cancel();
		};

		socketManager.loop();
		guard.assertNotFired();
		assert(stdout == ["ready", "partial", "second"]);
		assert(stderr == ["error one", "error two"]);
		assert(statuses == [23]);
		assert(callbacks.length == 3 && callbacks[$ - 1] == "exit");
		if (exitHeld)
			assert(callbacks == ["reaped", "ending", "exit"]);
		assert(liveAgentProcesses().length == 0);
	}
}

@("AgentProcess holds a JSON-RPC response below the codec")
unittest
{
	import core.time : msecs;
	import std.file : exists;
	import std.path : buildPath;

	auto scratch = TestDir("agent-rpc-read-hold");
	auto written = buildPath(scratch.path, "written");
	auto child = new AgentProcess(["sh", "-c", q"SH
		IFS= read -r request
		printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":0}'
		touch "$1"
		IFS= read -r request
		exit 0
SH", "test", written]);
	auto cleanup = new FixtureProcessCleanup(child);
	auto guard = HangGuard("held JSON-RPC response", &cleanup.kill);
	scope (exit) guard.cancel();
	bool answered, rejected;
	int[] statuses;
	child.holdReads();
	// The codec installs its own read handler while the lower gate is held.
	auto codec = child.attachJsonRpcCodec();
	JsonRpcRequest request;
	request.method = "probe";
	codec.sendRequest(request).then((JsonRpcResponse) {
		answered = true;
		child.closeInput();
	}, (Exception) { rejected = true; });
	void releaseWhenWritten()
	{
		if (guard.fired())
		{
			child.releaseReads();
			return;
		}
		if (!exists(written))
		{
			setTimeout(&releaseWhenWritten, 10.msecs);
			return;
		}
		setTimeout({
			assert(!answered && !rejected);
			child.releaseReads();
		}, 50.msecs);
	}
	releaseWhenWritten();
	child.onExit = (int status) { statuses ~= status; guard.cancel(); };

	socketManager.loop();
	guard.assertNotFired();
	assert(answered && !rejected && statuses == [0]);
}

@("A held reap delays RPC rejection until inherited stderr drains")
unittest
{
	import core.time : msecs;
	import std.file : write;
	import std.path : buildPath;

	auto scratch = TestDir("agent-held-rpc-eof");
	auto release = buildPath(scratch.path, "release");
	auto child = new AgentProcess(["sh", "-c", q"SH
		IFS= read -r request
		(
			exec 0<&- 1>&-
			while test ! -f "$1"; do sleep 0.01; done
			printf 'last stderr\n' >&2
		) &
		exit 17
SH", "test", release]);
	auto cleanup = new FixtureProcessCleanup(child, descendants: true);
	auto guard = HangGuard("held RPC EOF with inherited stderr", &cleanup.kill);
	scope (exit) guard.cancel();

	bool rejected;
	string[] callbacks;
	auto codec = child.attachJsonRpcCodec((string, DisconnectType) {
		assert(callbacks == ["last stderr", "reaped"]);
		callbacks ~= "codec closed";
	});
	child.onStderrLine = (string line) { callbacks ~= line; };
	child.onReaped = { callbacks ~= "reaped"; };
	child.onExit = (int status) {
		assert(status == 17);
		callbacks ~= "exit";
		guard.cancel();
	};
	JsonRpcRequest request;
	request.method = "unanswered";
	child.holdReads();
	codec.sendRequest(request).then((JsonRpcResponse) {
		assert(false, "The child never replies to this RPC");
	}, (Exception) {
		assert(callbacks == ["last stderr", "reaped", "codec closed", "exit"]);
		rejected = true;
	}).ignoreResult();

	void observeStdoutEOF()
	{
		if (guard.fired())
			return;
		if (!child.stdoutEOF)
		{
			setTimeout(&observeStdoutEOF, 10.msecs);
			return;
		}
		assert(!rejected && !child.stderrEOF && callbacks.length == 0);
		write(release, "");
	}
	void releaseOnReap()
	{
		if (guard.fired())
		{
			child.releaseReads();
			return;
		}
		if (!child.reaped)
		{
			setTimeout(&releaseOnReap, 10.msecs);
			return;
		}
		assert(callbacks.length == 0 && !rejected);
		child.releaseReads();
		setTimeout(&observeStdoutEOF, 10.msecs);
	}
	releaseOnReap();
	socketManager.loop();
	guard.assertNotFired();
	assert(rejected && callbacks == ["last stderr", "reaped", "codec closed", "exit"]);
}

@("AgentProcess bounds an inherited stdout pipe after releasing a held reap")
unittest
{
	import core.time : msecs;
	import core.sys.posix.signal : killPid = kill;
	import core.sys.posix.sys.types : pid_t;
	import std.conv : to;
	import std.file : write;
	import std.path : buildPath;

	auto scratch = TestDir("agent-held-inherited-pipe");
	auto hold = buildPath(scratch.path, "hold");
	write(hold, "");
	auto fixture = new FixtureProcessCleanup;
	auto handshake = new FixtureExitHandshake("held reap with inherited pipes", &fixture.kill);
	scope (exit) handshake.dispose();
	auto child = new AgentProcess(["sh", "-c",
		"IFS= read -r command\n" ~ holdDrainWriter ~ "exit 7", "drain",
		scratch.path, handshake.ackPath]);
	fixture.capture(child, true);

	pid_t descendant;
	string[] callbacks;
	child.onStdoutLine = (string line) {
		descendant = line.to!pid_t;
		callbacks ~= "output";
	};
	child.onReaped = { callbacks ~= "reaped"; };
	child.onEnding = (ProcessEnding cause, string reason) {
		assert(cause == ProcessEnding.reaped);
		callbacks ~= "ending";
	};
	child.onStdoutClosed = { callbacks ~= "stdout closed"; };
	child.onExit = (int status) {
		assert(status == 7 && descendant > 0 && killPid(descendant, 0) == 0);
		callbacks ~= "exit";
		write(buildPath(scratch.path, "release"), "");
		handshake.observedExit();
	};

	void releaseAfterReap()
	{
		if (handshake.fired())
			return;
		if (!child.reaped || !child.execStatusSettled)
		{
			setTimeout(&releaseAfterReap, 10.msecs);
			return;
		}
		assert(callbacks.length == 0 && child.pipeDrainTimer is null);
		child.releaseReads();
		assert(callbacks.length == 0 && child.pipeDrainTimer !is null);
	}
	child.holdReads();
	child.sendMessage("exit");
	releaseAfterReap();
	socketManager.loop();
	handshake.assertComplete();
	assert(callbacks == ["output", "reaped", "ending", "stdout closed", "exit"]);
	assert(liveAgentProcesses().length == 0);
}

@("Forced shutdown drains a reaped agent with held reads")
unittest
{
	import core.time : msecs;

	withAgentProcessRegistryForTest({
		auto child = new AgentProcess(["sh", "-c",
			"IFS= read -r command\nprintf 'last output\\n'\nexit 7"]);
		auto fixture = new FixtureProcessCleanup(child, true);
		auto guard = HangGuard("held agent exit and registry drain after forced shutdown", {
			fixture.kill();
			child.thawForEnd();
		});
		scope (exit) guard.cancel();

		string[] output;
		int[] statuses;
		bool drained;
		bool heldThroughReap;
		bool releasedByShutdown;
		child.onStdoutLine = (string line) { output ~= line; };
		child.onExit = (int status) {
			statuses ~= status;
			if (drained)
				guard.cancel();
		};

		void forceAfterReap()
		{
			if (guard.fired())
				return;
			if (!child.reaped || !child.execStatusSettled)
			{
				setTimeout(&forceAfterReap, 10.msecs);
				return;
			}
			heldThroughReap = output.length == 0 && statuses.length == 0 && !drained;
			killAllAgentProcesses();
			releasedByShutdown = !child.frozen;
			// Let the loop finish even if shutdown leaves the read gates held.
			child.thawForEnd();
		}

		child.holdReads();
		child.sendMessage("exit");
		closeAgentProcesses().then({
			drained = true;
			if (statuses.length)
				guard.cancel();
		}).ignoreResult();
		forceAfterReap();
		socketManager.loop();
		guard.assertNotFired();
		assert(heldThroughReap);
		assert(releasedByShutdown, "forced shutdown left a reaped agent's reads held");
		assert(output == ["last output"] && statuses == [7]);
		assert(drained && liveAgentProcesses().length == 0);
	});
}

version (linux)
@("AgentProcess delivers held stdin loss after buffered output if release precedes reap")
unittest
{
	foreach (releaseBeforeReap; [false, true])
		checkHeldStdinLoss(releaseBeforeReap);
}

version (linux)
@("AgentProcess publishes held stdin closure once before the worker reaps")
unittest
{
	checkHeldStdinLoss(false, true);
}

version (linux) version (unittest) private void checkHeldStdinLoss(bool releaseBeforeReap, bool waitForInputClosure = false)
{
	import core.time : msecs;
	import std.exception : assertThrown;
	import std.file : exists, write;
	import std.path : buildPath;

	auto scratch = TestDir("agent-held-stdin-loss");
	auto closed = buildPath(scratch.path, "closed");
	auto exitGate = buildPath(scratch.path, "exit");
	auto child = new AgentProcess(["sh", "-c", q"SH
		IFS= read -r command
		exec 0<&-
		echo buffered
		touch "$1"
		while test ! -f "$2"; do sleep 0.01; done
		exit 17
SH", "test", closed, exitGate]);
	auto cleanup = new FixtureProcessCleanup(child, descendants: true);
	auto guard = HangGuard("held stdin transport loss", &cleanup.kill);
	scope (exit) guard.cancel();
	scope (failure) cleanup.kill();

	int inputClosures;
	string[] callbacks;
	if (waitForInputClosure)
		child.onInputClosed = {
			assert(child.inputClosed && child.frozen && !child.reaped && callbacks.length == 0);
			++inputClosures;
		};
	child.onStdoutLine = (string line) { callbacks ~= line; };
	child.onEnding = (ProcessEnding cause, string reason) {
		assert(cause == (releaseBeforeReap ? ProcessEnding.transportLost : ProcessEnding.reaped));
		assert(callbacks == ["buffered"]);
		callbacks ~= "ending";
		if (releaseBeforeReap)
		{
			assert(!child.reaped);
			write(exitGate, "");
		}
	};
	child.onExit = (int status) {
		assert(status == 17);
		callbacks ~= "exit";
		guard.cancel();
	};
	void releaseAfterReap()
	{
		if (guard.fired() || child.reaped)
		{
			assert(callbacks.length == 0);
			assertThrown(child.sendMessage("after reap"));
			child.releaseReads();
		}
		else
			setTimeout(&releaseAfterReap, 10.msecs);
	}
	void releaseAfterStdinLoss()
	{
		if (guard.fired())
			return;
		if (!child.inputClosed)
		{
			setTimeout(&releaseAfterStdinLoss, 10.msecs);
			return;
		}
		assert(child.heldStdinLoss.length && !child.reaped && callbacks.length == 0);
		if (waitForInputClosure)
		{
			assert(inputClosures == 1);
			write(exitGate, "");
			releaseAfterReap();
			return;
		}
		child.releaseReads();
		assert(callbacks.length == 0);
	}
	void writeAfterStdinCloses()
	{
		if (guard.fired())
		{
			child.releaseReads();
			return;
		}
		if (!exists(closed))
		{
			setTimeout(&writeAfterStdinCloses, 10.msecs);
			return;
		}
		// If the event loop has already noticed the closed reader, the write
		// is rejected. Otherwise it triggers the transport disconnect.
		if (!child.inputClosed)
			child.sendMessage("after stdin closure");
		assert(callbacks.length == 0);
		if (releaseBeforeReap || waitForInputClosure)
			releaseAfterStdinLoss();
		else
		{
			write(exitGate, "");
			releaseAfterReap();
		}
	}
	child.holdReads();
	child.sendMessage("close stdin");
	writeAfterStdinCloses();
	socketManager.loop();
	guard.assertNotFired();
	if (waitForInputClosure)
		assert(inputClosures == 1);
	assert(callbacks == ["buffered", "ending", "exit"]);
}

version (linux)
@("AgentProcess changes read interest only after a successful freezer write")
unittest
{
	import core.time : msecs;
	import std.exception : assertThrown;
	import std.file : exists, mkdir, rmdir, remove, write;
	import std.path : buildPath;

	auto scratch = TestDir("agent-freezer-write-failure");
	enum path = "/run-test.scope";
	auto dir = scratch.path ~ path;
	mkdir(dir);
	write(dir ~ "/memory.events.local", "oom 0\noom_kill 0\n");
	write(dir ~ "/cgroup.procs", "");
	auto freezer = dir ~ "/cgroup.freeze";
	auto written = buildPath(scratch.path, "written");
	// A directory gives a deterministic write-open failure even as root.
	mkdir(freezer);
	auto child = new AgentProcess(["sh", "-c", q"SH
		while IFS= read -r line; do
			touch "$1"
			printf '%s\n' "$line"
		done
SH", "test", written]);
	auto cleanup = new FixtureProcessCleanup(child);
	auto guard = HangGuard("failed freeze and thaw", {
		if (child.frozen)
		{
			rmdir(freezer);
			write(freezer, "1");
			child.setFrozen(false);
		}
		cleanup.kill();
	});
	scope (exit) guard.cancel();

	string[] output;
	void checkHeld()
	{
		if (guard.fired())
			return;
		if (!exists(written))
		{
			setTimeout(&checkHeld, 10.msecs);
			return;
		}
		setTimeout({
			assert(output == ["live"] && child.frozen);
			rmdir(freezer);
			write(freezer, "1");
			child.setFrozen(false);
		}, 50.msecs);
	}
	child.onStdoutLine = (string line) {
		output ~= line;
		if (line == "live")
		{
			remove(written);
			rmdir(freezer);
			write(freezer, "0");
			child.setFrozen(true);
			remove(freezer);
			mkdir(freezer);
			assertThrown(child.setFrozen(false));
			assertThrown(child.onChildReaped(17));
			assert(!child.reaped && child.exitStatus == 0 && child.scopeHolder !is null);
			assert(child.frozen);
			child.sendMessage("held");
			checkHeld();
		}
		else
			child.closeInput();
	};
	attachMemoryScopeFixture(child, scratch.path, path, {
		assertThrown(child.setFrozen(true));
		assert(!child.frozen);
		child.sendMessage("live");
	});
	child.onExit = (int status) {
		assert(status == 0);
		guard.cancel();
	};
	socketManager.loop();
	guard.assertNotFired();
	assert(output == ["live", "held"]);
}

version (linux)
@("Agent launch restores the inherited open file limit")
unittest
{
	import std.conv : to;
	import cydo.foundation.process : withRaisedTestOpenFileLimit;

	withRaisedTestOpenFileLimit((ulong inherited, ulong raised) {
		auto child = new AgentProcess(SandboxInitLaunch([], ["/bin/sh", "-c", "ulimit -n"]));
		auto fixture = new FixtureProcessCleanup(child);
		auto guard = HangGuard("agent open file limit", &fixture.kill);
		scope (exit) guard.cancel();
		string[] output;
		int[] statuses;
		child.onStdoutLine = (string line) { output ~= line; };
		child.onExit = (int status) { guard.cancel(); statuses ~= status; };
		socketManager.loop();
		guard.assertNotFired();

		assert(statuses == [0]);
		assert(output == [inherited.to!string], to!string(output));
	});
}
