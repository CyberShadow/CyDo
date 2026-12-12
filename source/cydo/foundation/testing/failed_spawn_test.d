module cydo.foundation.testing.failed_spawn_test;

version (unittest):
version (linux)
unittest
{
    import core.stdc.errno : ECHILD, errno;
    import core.sys.posix.signal : SA_NOCLDWAIT, SIGCHLD, SIG_IGN, sigaction, sigaction_t;
    import core.sys.posix.stdlib : mkdtemp;
    import core.sys.posix.sys.types : pid_t;
    import core.sys.posix.sys.wait : waitpid, WNOHANG;
    import core.sys.posix.unistd : close, getpid, pipe, read, write;
    import std.conv : to;
    import std.exception : assertThrown;
    import std.file : rmdir, tempDir;
    import std.path : absolutePath, buildPath;
    import std.process : Config, ProcessException, spawnProcess;

    sigaction_t disposition;
    assert(sigaction(SIGCHLD, null, &disposition) == 0, "Could not query SIGCHLD disposition");
    assert(disposition.sa_handler != SIG_IGN && !(disposition.sa_flags & SA_NOCLDWAIT),
        "Failed-spawn test requires waitable children: SIGCHLD must not use SIG_IGN or SA_NOCLDWAIT");

    auto directoryTemplate = (buildPath(absolutePath(tempDir()), "cydo-failed-spawn-XXXXXX") ~ '\0').dup;
    assert(mkdtemp(directoryTemplate.ptr) !is null, "Could not create private spawn test directory");
    auto directory = directoryTemplate[0 .. $ - 1];
    scope (exit) rmdir(directory);
    auto missing = buildPath(directory, "missing");

    int[2] pidPipe;
    assert(pipe(pidPipe) == 0, "Could not create child PID pipe");
    scope (exit) close(pidPipe[0]);

    auto config = Config.inheritFDs;
    config.preExecDelegate = delegate() nothrow @nogc @trusted {
        const pid = getpid();
        return write(pidPipe[1], &pid, pid.sizeof) == pid.sizeof;
    };
    {
        scope (exit) close(pidPipe[1]);
        assertThrown!ProcessException(spawnProcess([missing], null, config));
    }

    pid_t pid;
    assert(read(pidPipe[0], &pid, pid.sizeof) == pid.sizeof && pid > 0,
        "Failed spawn did not report a child PID");
    int waitStatus;
    assert(waitpid(pid, &waitStatus, WNOHANG) == -1 && errno == ECHILD,
        "Failed spawn left child " ~ pid.to!string);
}
