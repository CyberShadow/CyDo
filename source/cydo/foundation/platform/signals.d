module cydo.foundation.platform.signals;

/// Shared by shutdown sources that dispatch on the event-loop thread.
final class ShutdownController
{
	private void delegate() onShutdown, onForceKill;
	private enum State { running, graceful, forced }
	private State state;

	this(void delegate() onShutdown, void delegate() onForceKill)
	{
		this.onShutdown = onShutdown;
		this.onForceKill = onForceKill;
	}

	bool inProgress() const
	{
		return state != State.running;
	}

	void requestGraceful()
	{
		if (inProgress)
			return;
		state = State.graceful;
		onShutdown();
	}

	void requestForce()
	{
		requestGraceful();
		if (state == State.forced)
			return;
		state = State.forced;
		onForceKill();
	}
}

@("Shutdown requests start gracefully and escalate at most once")
unittest
{
	foreach (forceFirst; [false, true])
	{
		string[] events;
		auto shutdown = new ShutdownController({ events ~= "shutdown"; }, { events ~= "force"; });
		assert(!shutdown.inProgress);
		if (forceFirst)
			shutdown.requestForce();
		else
		{
			shutdown.requestGraceful();
			shutdown.requestGraceful();
			assert(events == ["shutdown"]);
			shutdown.requestForce();
		}
		assert(shutdown.inProgress);
		shutdown.requestForce();
		shutdown.requestGraceful();
		assert(events == ["shutdown", "force"]);
	}
}

version (linux)
{
	import core.atomic : atomicOp;
	import core.sys.posix.signal : SA_RESTART, SIG_DFL, SIGINT, SIGPIPE, SIGTERM, SIG_IGN,
		sig_atomic_t, sigaction, sigaction_t, sigaddset, sigemptyset;
	import std.exception : errnoEnforce;

	import ae.net.asockets : DisconnectType;
	import ae.sys.data : Data;

	/// Ignore SIGPIPE so writes to closed pipes return EPIPE, which ae propagates
	/// as a normal disconnect. The unittest runner calls this too, so tests see
	/// production behavior.
	void initializeProcessSignals()
	{
		sigaction_t sa;
		sa.sa_handler = SIG_IGN;
		sigemptyset(&sa.sa_mask);
		errnoEnforce(sigaction(SIGPIPE, &sa, null) == 0, "sigaction(SIGPIPE)");
	}

	debug (AE_DEBUG_DATA_GUARD)
	{
		import core.sys.posix.signal : SA_ONSTACK, SA_RESETHAND, SA_SIGINFO,
			SIGBUS, SIGSEGV, sigaltstack, siginfo_t, stack_t;

		private extern(C) nothrow @nogc
		{
			int backtrace(void** frames, int capacity);
			void backtrace_symbols_fd(void** frames, int count, int fd);
		}

		align(16) private ubyte[64 * 1024] guardSignalStack;

		// Druntime runs thread-local constructors on the main thread and
		// core.thread workers. sigaltstack applies to the calling thread only.
		static this()
		{
			stack_t stack;
			stack.ss_sp = guardSignalStack.ptr;
			stack.ss_size = guardSignalStack.length;
			errnoEnforce(sigaltstack(&stack, null) == 0, "sigaltstack");
		}

		void initializeDataGuardSignals()
		{
			// Load the unwinder before entering any signal handler.
			void*[1] frame;
			backtrace(frame.ptr, cast(int) frame.length);

			sigaction_t action;
			action.sa_sigaction = &dataGuardFault;
			action.sa_flags = SA_SIGINFO | SA_RESETHAND | SA_ONSTACK;
			sigemptyset(&action.sa_mask);
			errnoEnforce(sigaction(SIGSEGV, &action, null) == 0, "sigaction(SIGSEGV)");
			errnoEnforce(sigaction(SIGBUS, &action, null) == 0, "sigaction(SIGBUS)");
		}

		private extern(C) void dataGuardFault(int signal, siginfo_t* info, void*) nothrow @nogc
		{
			import core.sys.posix.unistd : write;

			const name = signal == SIGSEGV ? "SIGSEGV at 0x" : "SIGBUS at 0x";
			write(2, name.ptr, name.length);
			char[size_t.sizeof * 2 + 1] address;
			auto value = cast(size_t) info.si_addr;
			foreach_reverse (i; 0 .. address.length - 1)
			{
				address.ptr[i] = "0123456789abcdef".ptr[value & 15];
				value >>= 4;
			}
			address[$ - 1] = '\n';
			write(2, address.ptr, address.length);

			// The preloaded unwinder can still take locks. Accept that risk for test diagnostics.
			void*[48] frames;
			backtrace_symbols_fd(frames.ptr, backtrace(frames.ptr, cast(int) frames.length), 2);
			// The faulting instruction runs again with the default disposition.
		}
	}

	unittest
	{
		import core.stdc.errno : EPIPE, errno;
		import core.sys.posix.unistd : close, pipe, write;

		sigaction_t current;
		errnoEnforce(sigaction(SIGPIPE, null, &current) == 0, "query SIGPIPE");
		assert(current.sa_handler == SIG_IGN, "The unittest runner must ignore SIGPIPE before running tests");

		sigaction_t defaults;
		defaults.sa_handler = SIG_DFL;
		sigemptyset(&defaults.sa_mask);
		errnoEnforce(sigaction(SIGPIPE, &defaults, null) == 0, "restore default SIGPIPE disposition");

		initializeProcessSignals();

		errnoEnforce(sigaction(SIGPIPE, null, &current) == 0, "query SIGPIPE");
		assert(current.sa_handler == SIG_IGN, "initializeProcessSignals must ignore SIGPIPE");

		int[2] fds;
		errnoEnforce(pipe(fds) == 0, "pipe");
		scope (exit) close(fds[1]);
		errnoEnforce(close(fds[0]) == 0, "close pipe reader");

		ubyte byteToWrite = 0;
		auto written = write(fds[1], &byteToWrite, 1);
		auto writeError = errno;
		assert(written == -1 && writeError == EPIPE, "Writing to a pipe with no reader must fail with EPIPE");
	}

	// Write end of the shutdown self-pipe; written to by the C signal handler.
	// Initialised in onShutdownRequested() before socketManager.loop() runs.
	private shared int shutdownPipeFd = -1;
	private shared sig_atomic_t signalDeliveries;

	/// Async-signal-safe SIGTERM/SIGINT handler: writes one byte to the self-pipe
	/// so the event loop thread picks it up without any GC interaction.
	extern(C) private nothrow @nogc
	void shutdownSignalHandler(int sig) @system
	{
		handleShutdownSignal!(null)(sig);
	}

	private nothrow @nogc void handleShutdownSignal(alias beforeSecondReset)(int sig)
	{
		import core.stdc.signal : raise;
		import core.sys.posix.unistd : write;

		const delivery = atomicOp!"+="(signalDeliveries, 1);
		if (delivery >= 2)
		{
			static if (!is(typeof(beforeSecondReset) == typeof(null)))
				if (delivery == 2)
					beforeSecondReset();

			sigaction_t defaults;
			defaults.sa_handler = SIG_DFL;
			sigemptyset(&defaults.sa_mask);
			sigaction(SIGTERM, &defaults, null);
			sigaction(SIGINT, &defaults, null);
			if (delivery > 2)
			{
				// Another thread can enter before delivery two resets the handlers.
				// POSIX raise targets this thread, where the handler mask holds the
				// signal pending until return with the default disposition.
				raise(sig);
				return;
			}
		}
		ubyte[1] b = [1];
		write(shutdownPipeFd, b.ptr, 1);
	}

	/// Self-pipe shutdown: installs signal handlers that write to a pipe; a
	/// daemon FileConnection on the read end drives the shutdown callback from
	/// within the event loop thread without acquiring the GC lock.
	// pipe2 is Linux-only; declare it directly rather than relying on druntime bindings.
	// ae's signal handlers acquire the GC lock, which can deadlock during GC.
	private extern(C) int pipe2(int* pipefd, int flags) nothrow @nogc @system;

	private void delegate(Data) shutdownPipeReader(ShutdownController shutdown)
	{
		uint deliveries;
		return (Data data) {
			foreach (i; 0 .. data.length)
			{
				switch (deliveries)
				{
					case 0:
						++deliveries;
						shutdown.requestGraceful();
						break;
					case 1:
						++deliveries;
						shutdown.requestForce();
						break;
					default:
						return;
				}
			}
		};
	}

	/// Dispatch graceful and forced shutdown requests on the event-loop thread.
	void onShutdownRequested(ShutdownController shutdown)
	{
		import core.sys.posix.fcntl : O_CLOEXEC, O_NONBLOCK;
		import ae.net.asockets : FileConnection;

		// pipe2 with O_CLOEXEC|O_NONBLOCK: FDs are not inherited by child processes
		// (claude, codex, etc.) and the write end never blocks in the signal handler.
		int[2] fds;
		pipe2(fds.ptr, O_CLOEXEC | O_NONBLOCK);

		// Daemon read connection — does not keep the event loop alive by itself.
		auto readConn = new FileConnection(fds[0]);
		readConn.daemonRead = true;
		readConn.handleReadData = shutdownPipeReader(shutdown);
		readConn.handleDisconnect = (string reason, DisconnectType) {
			import std.logger : infof;
			infof("shutdown pipe read end disconnected: %s", reason);
		};

		installShutdownSignalHandlers(fds[1]);
	}

	private void installShutdownSignalHandlers(int writeFd,
		typeof(&shutdownSignalHandler) handler = &shutdownSignalHandler)
	{
		shutdownPipeFd = writeFd;
		signalDeliveries = 0;
		sigaction_t sa;
		sa.sa_handler = handler;
		sa.sa_flags = SA_RESTART;
		sigemptyset(&sa.sa_mask);
		sigaddset(&sa.sa_mask, SIGTERM);
		sigaddset(&sa.sa_mask, SIGINT);
		sigaction(SIGTERM, &sa, null);
		sigaction(SIGINT,  &sa, null);
	}

	@("Shutdown pipe dispatches graceful shutdown and force kill once")
	unittest
	{
		import std.string : representation;

		string[] events;
		auto shutdown = new ShutdownController(
			{ events ~= "shutdown"; },
			{ events ~= "force kill"; },
		);
		auto read = shutdownPipeReader(shutdown);
		read(Data("".representation));
		assert(events.length == 0);
		read(Data("\x01".representation));
		assert(events == ["shutdown"]);
		read(Data("\x01\x01".representation));
		assert(events == ["shutdown", "force kill"]);
	}

	@("Control requests and signal deliveries share shutdown state")
	unittest
	{
		import std.string : representation;

		foreach (controlFirst; [false, true])
		{
			string[] events;
			auto shutdown = new ShutdownController({ events ~= "shutdown"; }, { events ~= "force"; });
			auto read = shutdownPipeReader(shutdown);
			if (controlFirst)
				shutdown.requestGraceful();
			read(Data("\x01".representation));
			shutdown.requestGraceful();
			assert(events == ["shutdown"]);
			if (!controlFirst)
				shutdown.requestForce();
			read(Data("\x01".representation));
			assert(events == ["shutdown", "force"]);
		}
	}

	@("A third shutdown signal takes its default disposition before the pipe is read")
	unittest
	{
		import core.stdc.signal : raise;
		import core.sys.posix.sys.wait : WIFSIGNALED, WTERMSIG, waitpid;
		import core.sys.posix.unistd : _exit, close, fork, read;

		foreach (third; [SIGTERM, SIGINT])
		{
			int[2] fds;
			auto opened = pipe2(fds.ptr, 0);
			assert(opened == 0);
			auto child = fork();
			assert(child >= 0);
			if (child == 0)
			{
				installShutdownSignalHandlers(fds[1]);
				raise(SIGTERM);
				raise(SIGINT);
				raise(third);
				_exit(1);
			}

			close(fds[1]);
			int status;
			auto reaped = waitpid(child, &status, 0);
			assert(reaped == child);
			assert(WIFSIGNALED(status) && WTERMSIG(status) == third);
			ubyte[3] bytes;
			auto delivered = read(fds[0], bytes.ptr, bytes.length);
			close(fds[0]);
			assert(delivered == 2 && bytes[0 .. 2] == [1, 1]);
		}
	}

	version (unittest)
	{
		private shared int secondDeliveryReadyFd;

		private nothrow @nogc void pauseSecondDelivery()
		{
			import core.sys.posix.unistd : pause, write;

			ubyte ready = 1;
			write(secondDeliveryReadyFd, &ready, 1);
			for (;;)
				pause();
		}

		extern(C) private nothrow @nogc void gatedShutdownSignalHandler(int sig)
		{
			handleShutdownSignal!pauseSecondDelivery(sig);
		}

		extern(C) private void* deliverSecondSignal(void*)
		{
			import core.stdc.signal : raise;

			raise(SIGINT);
			return null;
		}
	}

	@("A third shutdown signal reaches the default disposition during a concurrent second handler")
	unittest
	{
		import core.stdc.signal : raise;
		import core.sys.posix.signal : SIGALRM;
		import cydo.foundation.testing : hangTimeout;
		import core.sys.posix.pthread : pthread_create, pthread_t;
		import core.sys.posix.sys.wait : WIFSIGNALED, WTERMSIG, waitpid;
		import core.sys.posix.unistd : _exit, alarm, close, fork, read;

		foreach (third; [SIGTERM, SIGINT])
		{
			int[2] fds, ready;
			auto opened = pipe2(fds.ptr, 0);
			assert(opened == 0);
			auto readyOpened = pipe2(ready.ptr, 0);
			assert(readyOpened == 0);
			auto child = fork();
			assert(child >= 0);
			if (child == 0)
			{
				alarm(cast(uint) hangTimeout.total!"seconds");
				secondDeliveryReadyFd = ready[1];
				installShutdownSignalHandlers(fds[1], &gatedShutdownSignalHandler);
				raise(SIGTERM);

				pthread_t worker;
				if (pthread_create(&worker, null, &deliverSecondSignal, null) != 0)
					_exit(2);
				ubyte entered;
				if (read(ready[0], &entered, 1) != 1 || entered != 1)
					_exit(3);
				raise(third);
				_exit(1);
			}

			close(ready[0]);
			close(ready[1]);
			close(fds[1]);
			scope (exit) close(fds[0]);
			int status;
			auto reaped = waitpid(child, &status, 0);
			assert(reaped == child);
			assert(!(WIFSIGNALED(status) && WTERMSIG(status) == SIGALRM),
				"Timed out waiting for the second shutdown handler and third signal");
			assert(WIFSIGNALED(status) && WTERMSIG(status) == third);
			ubyte[2] bytes;
			auto delivered = read(fds[0], bytes.ptr, bytes.length);
			assert(delivered == 1 && bytes[0] == 1);
		}
	}

	version (unittest)
	{
		private shared uint restartProbeSignals;

		extern(C) private void countRestartProbeSignal(int) nothrow @nogc
		{
			atomicOp!"+="(restartProbeSignals, 1);
		}
	}

	@("Shutdown signals restart an interrupted pipe read")
	unittest
	{
		import core.atomic : atomicLoad, atomicStore;
		import core.stdc.errno : EINTR, errno;
		import core.sys.posix.pthread : pthread_kill, pthread_self;
		import core.sys.posix.unistd : close, read, readlink, write;
		import core.thread : Thread;
		import std.conv : to;
		import std.exception : errnoEnforce;
		import std.stdio : File;
		import std.string : split;

		version (X86_64) enum readNumber = "0";
		else version (AArch64) enum readNumber = "63";
		else static assert(0, "Add the architecture's Linux read syscall number");

		char[128] targetPath;
		auto length = readlink("/proc/thread-self", targetPath.ptr, targetPath.length);
		errnoEnforce(length > 0 && length < targetPath.length);
		auto syscallPath = "/proc/" ~ targetPath[0 .. length].idup ~ "/syscall";

		auto target = pthread_self();
		sigaction_t oldTerm, oldInt;
		assert(sigaction(SIGTERM, null, &oldTerm) == 0);
		assert(sigaction(SIGINT, null, &oldInt) == 0);
		auto oldWriter = shutdownPipeFd;
		auto oldDeliveries = signalDeliveries;
		scope (exit)
		{
			sigaction(SIGTERM, &oldTerm, null);
			sigaction(SIGINT, &oldInt, null);
			shutdownPipeFd = oldWriter;
			signalDeliveries = oldDeliveries;
		}

		foreach (forceNoRestart; [false, true])
		{
			int[2] fds;
			errnoEnforce(pipe2(fds.ptr, 0) == 0);
			scope (exit) foreach (fd; fds) close(fd);
			atomicStore(restartProbeSignals, 0u);
			installShutdownSignalHandlers(fds[1], &countRestartProbeSignal);
			if (forceNoRestart)
			{
				sigaction_t current;
				assert(sigaction(SIGTERM, null, &current) == 0);
				current.sa_flags &= ~SA_RESTART;
				assert(sigaction(SIGTERM, &current, null) == 0);
			}
			auto sender = new Thread({
				ubyte byteToWrite = 42;
				for (;;)
				{
					auto fields = File(syscallPath).readln().split();
					if (fields.length > 1 && fields[0] == readNumber
						&& fields[1][2 .. $].to!uint(16) == fds[0])
						break;
				}
				assert(pthread_kill(target, SIGTERM) == 0);
				while (!atomicLoad(restartProbeSignals)) {}
				assert(write(fds[1], &byteToWrite, 1) == 1);
			}).start();

			ubyte received;
			auto count = read(fds[0], &received, 1);
			auto error = errno;
			sender.join();
			assert(restartProbeSignals == 1);
			if (forceNoRestart)
				assert(count == -1 && error == EINTR);
			else
				assert(count == 1 && received == 42);
		}
	}
}
else version (Windows)
{
	import ae.net.sync : ThreadAnchor, thisThread;
	import ae.sys.windows.exception : wenforce;
	import core.atomic : atomicLoad, atomicOp, atomicStore;
	import core.sys.windows.windows : BOOL, DWORD, CTRL_BREAK_EVENT, CTRL_C_EVENT,
		FALSE, TRUE, SetConsoleCtrlHandler, Sleep;
	import std.exception : assumeWontThrow;

	void initializeProcessSignals() {}

	private __gshared ThreadAnchor.Wake shutdownWake;
	private shared bool acceptingConsoleEvents;
	private shared uint consoleDeliveries, handlersInFlight;

	version (CydoShutdownSmoke)
	{
		shared uint shutdownSmokeEntries;
		__gshared void function() nothrow @nogc shutdownSmokeAfterWake;
		void delegate() shutdownSmokeWaiting;

		uint shutdownSmokeInFlight()
		{
			return atomicLoad(handlersInFlight);
		}
	}

	private extern(Windows) BOOL shutdownConsoleHandler(DWORD kind) nothrow @nogc
	{
		if (kind != CTRL_C_EVENT && kind != CTRL_BREAK_EVENT)
			return FALSE;

		version (CydoShutdownSmoke) atomicOp!"+="(shutdownSmokeEntries, 1);
		atomicOp!"+="(handlersInFlight, 1);
		scope (exit) atomicOp!"-="(handlersInFlight, 1);
		if (!atomicLoad(acceptingConsoleEvents))
			return FALSE;
		if (atomicOp!"+="(consoleDeliveries, 1) > 2)
			return FALSE;
		shutdownWake.fire();
		version (CydoShutdownSmoke)
			if (shutdownSmokeAfterWake)
				shutdownSmokeAfterWake();
		return TRUE;
	}

	void onShutdownRequested(ShutdownController shutdown)
	{
		assert(shutdownWake is null, "Console shutdown is registered once per process");
		uint dispatched;
		shutdownWake = thisThread.addWake(() nothrow {
			const deliveries = atomicLoad(consoleDeliveries);
			// Wake can coalesce native notifications. Dispatch both deliveries in order.
			if (dispatched == 0 && deliveries >= 1)
			{
				++dispatched;
				assumeWontThrow(shutdown.requestGraceful());
			}
			if (dispatched == 1 && deliveries >= 2)
			{
				++dispatched;
				assumeWontThrow(shutdown.requestForce());
			}
		});
		atomicStore(acceptingConsoleEvents, true);
		SetConsoleCtrlHandler(&shutdownConsoleHandler, TRUE).wenforce("Install console shutdown handler");
	}

	void removeShutdownConsoleHandler()
	{
		// A callback scheduled before unregistration can enter after the drain.
		// Closing admission first prevents it from touching the wake.
		atomicStore(acceptingConsoleEvents, false);
		// In the smoke fallback case, model unregistration returning while a
		// handler is still running. Windows can itself wait for the handler.
		version (CydoShutdownSmoke) const unregister = shutdownSmokeWaiting is null;
		else enum unregister = true;
		if (unregister)
			SetConsoleCtrlHandler(&shutdownConsoleHandler, FALSE).wenforce("Remove console shutdown handler");
		while (atomicLoad(handlersInFlight) != 0)
		{
			version (CydoShutdownSmoke)
				if (shutdownSmokeWaiting)
					shutdownSmokeWaiting();
			Sleep(1);
		}
	}
}
