module cydo.terminal_smoke;

import core.sys.windows.windows;
import cydo.foundation.platform.terminal : readSecretInput, readSecretLine, stdinIsTerminal, writeStderr;
import cydo.runtime.logging : RobustStderrLogger;
import std.algorithm.searching : canFind;
import std.array : array;
import std.exception : collectException;
import std.format : format;
import std.range : repeat;
import std.stdio : writeln;
import std.utf : toUTF16;

void main()
{
	testRedirectedStdin();
	testConsole();
}

private void testRedirectedStdin()
{
	auto logger = new RobustStderrLogger();
	logger.info("terminal smoke redirected stderr: caf\u00e9 \u20ac");

	assert(!stdinIsTerminal(), "Redirected stdin was detected as a terminal");
	bool callbackRan;
	auto rejection = collectException(readSecretInput({ callbackRan = true; }));
	assert(!callbackRan, "Secret input invoked its callback with redirected stdin");
	assert(rejection !is null, "Secret input accepted redirected stdin");
	writeln("Passed secret input rejection with redirected stdin");
}

private void testConsole()
{
	// Give this process its own console without changing the runner's code pages.
	auto stdoutPipe = GetStdHandle(STD_OUTPUT_HANDLE);
	auto stderrPipe = GetStdHandle(STD_ERROR_HANDLE);
	FreeConsole();
	checkWindows(AllocConsole() != 0, "AllocConsole");
	scope (exit) FreeConsole();
	checkWindows(SetStdHandle(STD_OUTPUT_HANDLE, stdoutPipe) != 0, "Restore stdout pipe");
	checkWindows(SetConsoleCP(437) != 0, "SetConsoleCP");
	checkWindows(SetConsoleOutputCP(437) != 0, "SetConsoleOutputCP");

	auto input = CreateFileW("CONIN$"w.ptr, GENERIC_READ | GENERIC_WRITE,
		FILE_SHARE_READ | FILE_SHARE_WRITE, null, OPEN_EXISTING, 0, null);
	checkWindows(input != INVALID_HANDLE_VALUE, "Open CONIN$");
	scope (exit) CloseHandle(input);
	checkWindows(SetStdHandle(STD_INPUT_HANDLE, input) != 0, "Bind console stdin");
	assert(stdinIsTerminal(), "Console stdin was not detected as a terminal");

	auto screen = CreateFileW("CONOUT$"w.ptr, GENERIC_READ,
		FILE_SHARE_READ | FILE_SHARE_WRITE, null, OPEN_EXISTING, 0, null);
	checkWindows(screen != INVALID_HANDLE_VALUE, "Open readable CONOUT$");
	scope (exit) CloseHandle(screen);
	auto output = CreateFileW("CONOUT$"w.ptr, GENERIC_WRITE,
		FILE_SHARE_READ | FILE_SHARE_WRITE, null, OPEN_EXISTING, 0, null);
	checkWindows(output != INVALID_HANDLE_VALUE, "Open write-only CONOUT$");
	scope (exit) CloseHandle(output);
	checkWindows(SetStdHandle(STD_ERROR_HANDLE, output) != 0, "Bind write-only console stderr");
	scope (exit) checkWindows(SetStdHandle(STD_ERROR_HANDLE, stderrPipe) != 0, "Restore stderr pipe");

	enum originalMode = ENABLE_WINDOW_INPUT;
	enum secretMode = originalMode | ENABLE_PROCESSED_INPUT | ENABLE_LINE_INPUT;
	checkWindows(SetConsoleMode(input, originalMode) != 0, "Disable line and processed input");
	checkWindows(FlushConsoleInputBuffer(input) != 0, "FlushConsoleInputBuffer");
	checkWindows(SetConsoleCursorPosition(output, COORD(0, 0)) != 0, "Position prompt cursor");

	// Put the surrogate pair across the 256-unit ReadConsoleW chunk boundary.
	auto prefix = repeat('x', 255).array;
	enqueueLine(input, prefix.toUTF16 ~ "\U0001f642\u00e9 tail"w);
	char[] secret;
	readSecretInput({
		enum modeMask = ENABLE_PROCESSED_INPUT | ENABLE_LINE_INPUT | ENABLE_ECHO_INPUT;
		assert((inputMode(input) & modeMask) == (secretMode & modeMask),
			"Secret input did not enable processed line input with echo disabled");
		secret = readSecretLine("Mot de passe priv\u00e9 : ");
	});
	assert(secret == prefix ~ "\U0001f642\u00e9 tail\n",
		"Console secret did not preserve the full UTF-8 line and LF under CP437");
	assert(inputMode(input) == originalMode, "Console input mode changed after the read");
	assertScreenText(screen, COORD(0, 0), "Mot de passe priv\u00e9 : "w);

	checkWindows(SetConsoleCursorPosition(output, COORD(0, 1)) != 0, "Position stderr cursor");
	writeStderr(cast(const(ubyte)[]) "Erreur : \u00e9\u20ac");
	assertScreenText(screen, COORD(0, 1), "Erreur : \u00e9\u20ac"w);

	enum withEcho = secretMode | ENABLE_ECHO_INPUT;
	checkWindows(SetConsoleMode(input, withEcho) != 0, "Enable console echo");
	auto expected = new Exception("injected callback exception");
	assert(collectException(readSecretInput({
		assert((inputMode(input) & ENABLE_ECHO_INPUT) == 0, "Echo was enabled inside the failing callback");
		throw expected;
	})) is expected, "Secret input changed the callback exception");
	assert(inputMode(input) == withEcho, "Console input mode changed after the callback threw");

	// Read this line through NUL afterward to prove the failed prompt consumed no input.
	checkWindows(SetConsoleMode(input, originalMode) != 0, "Restore initial mode for failure cases");
	enqueueLine(input, "unread password"w);
	auto queued = pendingInputEvents(input);
	checkWindows(SetStdHandle(STD_ERROR_HANDLE, INVALID_HANDLE_VALUE) != 0, "Bind invalid stderr");
	writeStderr(cast(const(ubyte)[]) "Best-effort log");
	assert(collectException(readSecretInput({ readSecretLine("Password: "); })) !is null,
		"Secret input accepted an invalid prompt output handle");
	assert(inputMode(input) == originalMode, "Console input mode changed after the prompt failed");
	assert(pendingInputEvents(input) == queued, "Failed prompt consumed queued console input");

	auto sink = CreateFileW("NUL"w.ptr, GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE,
		null, OPEN_EXISTING, 0, null);
	checkWindows(sink != INVALID_HANDLE_VALUE, "Open NUL");
	scope (exit) CloseHandle(sink);
	checkWindows(SetStdHandle(STD_ERROR_HANDLE, sink) != 0, "Bind NUL stderr");
	assert(readConsoleSecret() == "unread password\n", "NUL prompt lost the queued password");

	checkWindows(SetStdHandle(STD_ERROR_HANDLE, output) != 0, "Rebind write-only console stderr");
	enqueueLine(input, "\x1a"w);
	char[] eofSecret;
	auto eof = collectException(eofSecret = readConsoleSecret());
	assert(eof !is null && eof.msg.canFind("End of input"), "Ctrl+Z did not report end of input");
	assert(eofSecret is null, "Ctrl+Z returned a password");
	assert(inputMode(input) == originalMode, "Console input mode changed after end of input");
	writeln("Passed CP437 console secret input, mode restoration, Unicode stderr, prompt failure, and EOF");
}

private char[] readConsoleSecret()
{
	char[] secret;
	readSecretInput({ secret = readSecretLine("Password: "); });
	return secret;
}

private DWORD inputMode(HANDLE input)
{
	DWORD mode;
	checkWindows(GetConsoleMode(input, &mode) != 0, "GetConsoleMode");
	return mode;
}

private DWORD pendingInputEvents(HANDLE input)
{
	DWORD count;
	checkWindows(GetNumberOfConsoleInputEvents(input, &count) != 0, "GetNumberOfConsoleInputEvents");
	return count;
}

private void enqueueLine(HANDLE input, const(wchar)[] line)
{
	auto keys = new INPUT_RECORD[line.length + 1];
	foreach (i, ref key; keys)
	{
		key.EventType = KEY_EVENT;
		key.KeyEvent.bKeyDown = 1;
		key.KeyEvent.wRepeatCount = 1;
		key.KeyEvent.wVirtualKeyCode = i == line.length ? VK_RETURN : 'X';
		key.KeyEvent.UnicodeChar = i == line.length ? '\r' : line[i];
		if (key.KeyEvent.UnicodeChar == '\x1a')
		{
			key.KeyEvent.wVirtualKeyCode = 'Z';
			key.KeyEvent.dwControlKeyState = LEFT_CTRL_PRESSED;
		}
	}
	DWORD count;
	checkWindows(WriteConsoleInputW(input, keys.ptr, cast(DWORD) keys.length, &count) != 0,
		"WriteConsoleInputW");
	assert(count == keys.length, "Console accepted only part of the injected line");
}

private void assertScreenText(HANDLE output, COORD position, const(wchar)[] expected)
{
	auto rendered = new wchar[expected.length];
	DWORD count;
	checkWindows(ReadConsoleOutputCharacterW(output, rendered.ptr, cast(DWORD) rendered.length,
		position, &count) != 0, "ReadConsoleOutputCharacterW");
	assert(count == expected.length && rendered == expected,
		format("Console row %d contains %(%04x %), expected %(%04x %)",
			position.Y, cast(const(ushort)[]) rendered[0 .. count], cast(const(ushort)[]) expected));
}

private void checkWindows(bool succeeded, string operation)
{
	assert(succeeded, format("%s failed with Windows error %d", operation, GetLastError()));
}
