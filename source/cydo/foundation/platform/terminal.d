module cydo.foundation.platform.terminal;

version (Posix)
{
	import core.stdc.errno : EINTR, errno;
	import core.sys.posix.unistd : STDIN_FILENO, STDERR_FILENO, isatty, write;

	bool stdinIsTerminal()
	{
		return isatty(STDIN_FILENO) != 0;
	}

	private import core.sys.posix.termios : ECHO, TCSANOW, termios;

	version (CRuntime_Musl)
	{
		// Druntime lacks these termios bindings for musl.
		extern (C) private nothrow @nogc int tcgetattr(int, termios*);
		extern (C) private nothrow @nogc int tcsetattr(int, int, const scope termios*);
	}
	else
		private import core.sys.posix.termios : tcgetattr, tcsetattr;

	private import core.sys.posix.signal : SIGHUP, SIGINT, SIGPIPE, SIGQUIT, SIGTERM;

	private enum terminatingSignals = [SIGINT, SIGQUIT, SIGHUP, SIGTERM, SIGPIPE];
	private __gshared termios originalTerminalSettings;

	extern (C) private nothrow @nogc void restoreOnSignal(int signum)
	{
		import core.stdc.signal : raise;

		tcsetattr(STDIN_FILENO, TCSANOW, &originalTerminalSettings);
		// SA_RESETHAND has restored the default disposition. The signal
		// stays pending until this handler returns.
		raise(signum);
	}

	/// Read secret input with echo disabled for the duration of the callback.
	void readSecretInput(scope void delegate() readInput)
	{
		import core.sys.posix.signal : SA_RESETHAND, SIGTTOU, sigaction, sigaction_t,
			sigaddset, sigemptyset;
		import std.exception : errnoEnforce;

		errnoEnforce(tcgetattr(STDIN_FILENO, &originalTerminalSettings) == 0, "Read terminal settings");
		sigaction_t action;
		action.sa_handler = &restoreOnSignal;
		action.sa_flags = SA_RESETHAND;
		sigemptyset(&action.sa_mask);
		foreach (signum; terminatingSignals)
			sigaddset(&action.sa_mask, signum);
		sigaddset(&action.sa_mask, SIGTTOU);

		// Arm every signal handler before changing the terminal. Scope exit
		// restores the terminal before restoring the old signal dispositions.
		sigaction_t[terminatingSignals.length] previous;
		size_t installed;
		scope (exit)
			foreach (i; 0 .. installed)
				errnoEnforce(sigaction(terminatingSignals[i], &previous[i], null) == 0,
					"Restore password prompt signal disposition");
		foreach (i, signum; terminatingSignals)
		{
			errnoEnforce(sigaction(signum, &action, &previous[i]) == 0,
				"Install password prompt signal handler");
			++installed;
		}

		auto hidden = originalTerminalSettings;
		hidden.c_lflag &= ~ECHO;
		scope (exit)
			errnoEnforce(tcsetattr(STDIN_FILENO, TCSANOW, &originalTerminalSettings) == 0,
				"Restore terminal echo");
		errnoEnforce(tcsetattr(STDIN_FILENO, TCSANOW, &hidden) == 0, "Disable terminal echo");

		readInput();
	}

	char[] readSecretLine(string prompt)
	{
		import std.stdio : stdin, stderr;

		stderr.write(prompt);
		stderr.flush();
		char[] line;
		stdin.readln(line, '\n');
		stderr.writeln();
		return line;
	}

	void writeStderr(scope const(ubyte)[] msg) @trusted
	{
		writeAllIgnoringErrors(STDERR_FILENO, msg,
			(int wfd, const scope void* data, size_t n) => write(wfd, data, n));
	}

	private bool writeAllIgnoringErrors(
		int fd,
		scope const(ubyte)[] msg,
		scope ptrdiff_t delegate(int, const scope void*, size_t) writer,
	) @trusted
	{
		size_t pos = 0;
		while (pos < msg.length)
		{
			auto written = writer(fd, msg.ptr + pos, msg.length - pos);
			if (written > 0)
			{
				pos += cast(size_t) written;
				continue;
			}
			if (written < 0 && errno == EINTR)
				continue;
			return false;
		}
		return true;
	}

	@safe unittest
	{
		import std.string : representation;

		static size_t callCount;
		static size_t[] callLengths;
		callCount = 0;
		callLengths.length = 0;

		ptrdiff_t writer(int, const scope void*, size_t len) @trusted
		{
			callLengths ~= len;
			++callCount;
			if (callCount == 1)
				return 2;
			if (callCount == 2)
				return 1;
			return cast(ptrdiff_t) len;
		}

		const(ubyte)[] payload = cast(const(ubyte)[]) "abcdef".representation;
		assert(writeAllIgnoringErrors(2, payload, &writer));
		assert(callCount == 3);
		assert(callLengths == [6, 4, 3]);
	}

	@safe unittest
	{
		import std.string : representation;

		static size_t callCount;
		callCount = 0;

		ptrdiff_t writer(int, const scope void*, size_t len) @trusted
		{
			++callCount;
			if (callCount == 1)
			{
				errno = EINTR;
				return -1;
			}
			return cast(ptrdiff_t) len;
		}

		const(ubyte)[] payload = cast(const(ubyte)[]) "abc".representation;
		assert(writeAllIgnoringErrors(2, payload, &writer));
		assert(callCount == 2);
	}

	@safe unittest
	{
		import std.string : representation;

		static size_t callCount;
		callCount = 0;

		ptrdiff_t writer(int, const scope void*, size_t) @trusted
		{
			++callCount;
			errno = 5;
			return -1;
		}

		const(ubyte)[] payload = cast(const(ubyte)[]) "abc".representation;
		assert(!writeAllIgnoringErrors(2, payload, &writer));
		assert(callCount == 1);
	}
}
else version (Windows)
{
	import core.sys.windows.windows : DWORD, ENABLE_ECHO_INPUT, ENABLE_LINE_INPUT,
		ENABLE_PROCESSED_INPUT, ERROR_INVALID_FUNCTION, FILE_TYPE_CHAR, GetConsoleMode, GetFileType,
		GetLastError, GetStdHandle, ReadConsoleW, SetConsoleMode, STD_ERROR_HANDLE, STD_INPUT_HANDLE,
		WriteConsoleW, WriteFile;

	bool stdinIsTerminal()
	{
		DWORD mode;
		return GetConsoleMode(GetStdHandle(STD_INPUT_HANDLE), &mode) != 0;
	}

	void readSecretInput(scope void delegate() readInput)
	{
		import std.exception : enforce;

		auto input = GetStdHandle(STD_INPUT_HANDLE);
		DWORD mode;
		enforce(GetConsoleMode(input, &mode) != 0, "Secret input requires a Windows console");
		auto secretMode = (mode | ENABLE_LINE_INPUT | ENABLE_PROCESSED_INPUT) & ~ENABLE_ECHO_INPUT;
		// Ctrl+C or Ctrl+Break can terminate the process before scope cleanup restores echo.
		enforce(SetConsoleMode(input, secretMode) != 0, "Set Windows console mode for password input");
		scope (exit)
			enforce(SetConsoleMode(input, mode) != 0, "Restore console echo");

		readInput();
	}

	char[] readSecretLine(string prompt)
	{
		import std.array : appender;
		import std.exception : enforce;
		import std.utf : toUTF8;

		enforce(writeStderrBytes(cast(const(ubyte)[]) prompt), "Write password prompt to stderr");
		auto input = GetStdHandle(STD_INPUT_HANDLE);
		wchar[256] buffer;
		auto line = appender!(wchar[])();
		do
		{
			DWORD count;
			enforce(ReadConsoleW(input, buffer.ptr, buffer.length, &count, null) != 0 && count != 0,
				"Read password from Windows console");
			line.put(buffer[0 .. count]);
		}
		while (line.data[$ - 1] != '\n');

		enforce(writeStderrBytes(cast(const(ubyte)[]) "\r\n"), "Write password prompt newline to stderr");
		auto text = line.data;
		enforce(text[0] != '\x1a', "End of input at Windows password prompt");
		if (text.length >= 2 && text[$ - 2] == '\r')
		{
			text[$ - 2] = '\n';
			text = text[0 .. $ - 1];
		}
		return toUTF8(text).dup;
	}

	void writeStderr(scope const(ubyte)[] msg) @trusted
	{
		import std.utf : UTFException;

		try
			writeStderrBytes(msg);
		catch (UTFException)
		{
			// Console logging is best effort, including when a record contains invalid UTF-8.
		}
	}

	private bool writeStderrBytes(scope const(ubyte)[] msg) @trusted
	{
		import std.algorithm.comparison : min;
		import std.utf : toUTF16;

		auto handle = GetStdHandle(STD_ERROR_HANDLE);
		if (GetFileType(handle) == FILE_TYPE_CHAR)
		{
			const wide = toUTF16(cast(const(char)[]) msg);
			const(wchar)[] text = wide;
			while (text.length)
			{
				DWORD written;
				auto length = cast(DWORD) min(text.length, DWORD.max);
				if (!WriteConsoleW(handle, text.ptr, length, &written, null))
				{
					// NUL is FILE_TYPE_CHAR but does not support the console write operation.
					if (GetLastError() == ERROR_INVALID_FUNCTION && text.length == wide.length)
						break;
					return false;
				}
				if (!written)
					return false;
				text = text[written .. $];
			}
			if (!text.length)
				return true;
		}

		while (msg.length)
		{
			DWORD written;
			auto length = cast(DWORD) min(msg.length, DWORD.max);
			if (!WriteFile(handle, msg.ptr, length, &written, null) || written == 0)
				return false;
			msg = msg[written .. $];
		}
		return true;
	}
}
