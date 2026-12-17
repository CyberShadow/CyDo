"""Exercise sandbox-init directly and through real launch wrappers."""

import errno
import json
import os
import resource
import select
import signal
import stat
import struct
import subprocess
import sys
import tempfile
import time
import unittest
from contextlib import ExitStack, contextmanager
from pathlib import Path


HANG_TIMEOUT = 540
PID_NAMESPACE = (
    "bwrap", "--unshare-pid", "--as-pid-1", "--die-with-parent",
    "--ro-bind", "/", "/", "--proc", "/proc", "--",
)
LAUNCH_FORMS = {
    "direct": (),
    "env": ("env", "-i", f"PATH={os.environ['PATH']}"),
    "bwrap fs-only": ("bwrap", "--dev-bind", "/", "/", "--"),
    "bwrap PID 1": PID_NAMESPACE,
}


def reap_orphan():
    pid_read, pid_write = os.pipe()
    release_read, release_write = os.pipe()
    parent = os.fork()
    if parent == 0:
        orphan = os.fork()
        if orphan == 0:
            os.close(pid_write)
            os.close(release_write)
            os.read(release_read, 1)
            os._exit(0)
        os.write(pid_write, str(orphan).encode())
        os._exit(0)

    os.close(pid_write)
    os.close(release_read)
    os.waitpid(parent, 0)
    with os.fdopen(pid_read) as child_pid:
        orphan = Path("/proc") / child_pid.read()
    status = dict(line.split(":", 1) for line in (orphan / "status").read_text().splitlines())
    if status["PPid"].strip() != "1":
        raise AssertionError(f"{orphan} was not adopted by namespace init")

    os.write(release_write, b"x")
    os.close(release_write)
    while orphan.exists():
        time.sleep(0.01)


def leave_background_process():
    if os.fork() == 0:
        # Keep the output pipe open until the namespace is torn down.
        print("ready", flush=True)
        while True:
            signal.pause()
    if sys.stdin.buffer.read(1) != b"x":
        raise AssertionError("test driver closed stdin before releasing the agent")


def forward_term(expected_direct_parent=True):
    def on_term(signum, frame):
        sys.exit(42)

    parent = os.getppid()
    if expected_direct_parent:
        assert parent == 1, "agent is not a child of namespace init"
    else:
        assert parent > 1, "worker has no intermediate supervisor"
        status = Path(f"/proc/{parent}/status").read_text().splitlines()
        assert "PPid:\t1" in status, "supervisor is not a child of namespace init"
    signal.signal(signal.SIGTERM, on_term)
    # The init hands us the launcher's signal mask unchanged.
    signal.pthread_sigmask(signal.SIG_UNBLOCK, {signal.SIGTERM})
    os.kill(1, signal.SIGTERM)
    while True:
        signal.pause()


def forward_term_through_supervisor():
    forward_term(expected_direct_parent=False)


def kill_supervisor():
    parent = os.getppid()
    assert parent > 1, "worker has no intermediate supervisor"
    os.kill(parent, signal.SIGKILL)
    while True:
        signal.pause()


@contextmanager
def launch(*args, pass_fds=()):
    with subprocess.Popen(
        args,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        start_new_session=True,
        pass_fds=pass_fds,
    ) as process:
        try:
            yield process
        finally:
            if process.returncode is None:
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                process.wait(timeout=HANG_TIMEOUT)


def report_pid_and_check_status_fd():
    fd = int(sys.argv[3])
    try:
        os.fstat(fd)
    except OSError as error:
        if error.errno != errno.EBADF:
            raise
    else:
        raise AssertionError(f"exec status fd {fd} is still open")
    print(os.getpid(), flush=True)
    if sys.stdin.buffer.read(1) != b"x":
        raise AssertionError("test driver closed stdin before releasing the agent")


def open_bound_device():
    path = "/dev/cydo-test-null"
    assert stat.S_ISCHR(os.stat(path).st_mode)
    try:
        with open(path, "rb") as device:
            assert device.read(1) == b""
    except PermissionError as error:
        print(error.errno)
    else:
        print("opened")


class SandboxInitTests(unittest.TestCase):
    def sandbox(self, *command, init_launcher=(), supervised=False):
        options = ("--require-non-init-parent",) if supervised else ()
        return launch(*PID_NAMESPACE, *init_launcher, CYDO, "sandbox-init", *options, "--", *command)

    def agent(self, function, *, supervised=False):
        return self.sandbox(
            sys.executable, __file__, "--agent", function.__name__, supervised=supervised,
        )

    def wait_until_ready(self, process):
        expected = b"ready\n"
        marker = bytearray()
        deadline = time.monotonic() + HANG_TIMEOUT
        while len(marker) < len(expected):
            remaining = max(0, deadline - time.monotonic())
            readable, _, _ = select.select([process.stdout], [], [], remaining)
            self.assertTrue(readable, "background child did not become ready")
            chunk = process.stdout.read1(len(expected) - len(marker))
            self.assertTrue(chunk, "background child closed stdout before becoming ready")
            marker.extend(chunk)
        self.assertEqual(marker, expected)

    def assert_exit(self, process, expected, input_data=None):
        _, stderr = process.communicate(input_data, timeout=HANG_TIMEOUT)
        self.assertEqual(process.returncode, expected, stderr.decode(errors="replace"))

    def test_reaps_adopted_orphan_while_agent_runs(self):
        with self.agent(reap_orphan) as process:
            try:
                self.assert_exit(process, 0)
            except subprocess.TimeoutExpired:
                self.fail("namespace init did not reap the orphan")

    def test_exit_kills_live_background_process(self):
        with self.agent(leave_background_process) as process:
            self.wait_until_ready(process)
            self.assert_exit(process, 0, b"x")

    def test_device_bind_controls_open(self):
        for flag, expected in (("--dev-bind", "opened"), ("--ro-bind", str(errno.EACCES))):
            with self.subTest(flag=flag), launch(
                *PID_NAMESPACE[:-1], "--dev", "/dev",
                flag, "/dev/null", "/dev/cydo-test-null", "--remount-ro", "/dev",
                "--", CYDO, "sandbox-init", "--",
                sys.executable, __file__, "--agent", "open_bound_device",
            ) as process:
                stdout, stderr = process.communicate(timeout=HANG_TIMEOUT)
                self.assertEqual(process.returncode, 0, stderr.decode(errors="replace"))
                self.assertEqual(stdout.decode().strip(), expected)

    def test_propagates_exit_code(self):
        for supervised in (False, True):
            with self.subTest(supervised=supervised), self.sandbox(
                sys.executable, "-c", "raise SystemExit(37)", supervised=supervised,
            ) as process:
                self.assert_exit(process, 37)

    def test_reaps_main_child_with_inherited_sigchld_ignored(self):
        init_launcher = (
            sys.executable, "-c",
            "import os, signal, sys; "
            "signal.signal(signal.SIGCHLD, signal.SIG_IGN); "
            "os.execv(sys.argv[1], sys.argv[1:])",
        )
        with self.sandbox(
            sys.executable, "-c", "raise SystemExit(37)", init_launcher=init_launcher,
        ) as process:
            self.assert_exit(process, 37)

    def test_forwards_inherited_ignored_and_blocked_sigterm(self):
        init_launcher = (
            sys.executable, "-c",
            "import os, signal, sys; "
            "signal.signal(signal.SIGTERM, signal.SIG_IGN); "
            "signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGTERM}); "
            "os.execv(sys.argv[1], sys.argv[1:])",
        )
        with self.sandbox(
            sys.executable, __file__, "--agent", "forward_term", init_launcher=init_launcher,
        ) as process:
            self.assert_exit(process, 42)

    def test_maps_signal_death_to_exit_status(self):
        with self.sandbox(
            sys.executable, "-c", "import os, signal; os.kill(os.getpid(), signal.SIGTERM)",
        ) as process:
            self.assert_exit(process, 128 + signal.SIGTERM)

    def test_forwards_sigterm_sent_directly_to_init(self):
        for function in (forward_term, forward_term_through_supervisor):
            with self.subTest(agent=function.__name__), self.agent(
                function, supervised=function is forward_term_through_supervisor,
            ) as process:
                self.assert_exit(process, 42)

    def test_intermediate_supervisor_death_exits_namespace(self):
        with self.agent(kill_supervisor, supervised=True) as process:
            self.assert_exit(process, 128 + signal.SIGKILL)

    def test_outer_bwrap_death_kills_namespace(self):
        with self.agent(leave_background_process) as process:
            self.wait_until_ready(process)
            process.kill()
            # Leave stdin open so its EOF cannot make the agent exit. EOF on
            # stdout proves that the background child lost its pipe writer.
            readable, _, _ = select.select([process.stdout], [], [], HANG_TIMEOUT)
            self.assertTrue(readable, "namespace survived the death of outer bwrap")
            self.assertEqual(process.stdout.read1(1), b"")
            self.assertEqual(process.wait(timeout=HANG_TIMEOUT), -signal.SIGKILL)

    def test_exec_failure_exits_with_diagnostic(self):
        command = "/cydo-test-nonexistent-command"
        with self.sandbox(command) as process:
            _, stderr = process.communicate(timeout=HANG_TIMEOUT)
            self.assertEqual(process.returncode, 127, stderr.decode(errors="replace"))
            self.assertIn(command.encode(), stderr)


class SandboxInitOptionTests(unittest.TestCase):
    def read_limits(self, *options):
        # getrlimit reports both values in bytes, seconds, or descriptor counts.
        command = (
            "import json, resource; "
            "print(json.dumps([resource.getrlimit(limit) for limit in "
            "(resource.RLIMIT_AS, resource.RLIMIT_CPU, resource.RLIMIT_FSIZE, "
            "resource.RLIMIT_NOFILE)]))"
        )
        with launch(CYDO, "sandbox-init", *options, "--", sys.executable, "-c", command) as process:
            stdout, stderr = process.communicate(timeout=HANG_TIMEOUT)
            self.assertEqual(process.returncode, 0, stderr.decode(errors="replace"))
            return [tuple(limit) for limit in json.loads(stdout)]

    def test_limit_options_apply_to_command(self):
        address_space = 256 * 1024 * 1024
        cpu_time = 30
        file_size = 1024 * 1024
        soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
        open_files = 63 if soft == 64 else 64
        self.assertEqual(
            self.read_limits(
                "--address-space-limit", str(address_space),
                "--cpu-time-limit", str(cpu_time),
                "--file-size-limit", str(file_size),
                "--open-file-limit", str(open_files),
            ),
            [(address_space, address_space), (cpu_time, cpu_time),
             (file_size, file_size), (open_files, hard)],
        )

    def test_without_limit_options_command_inherits_parent_limits(self):
        self.assertEqual(
            self.read_limits(),
            [resource.getrlimit(limit) for limit in (
                resource.RLIMIT_AS, resource.RLIMIT_CPU, resource.RLIMIT_FSIZE,
                resource.RLIMIT_NOFILE,
            )],
        )

    def test_keep_fd_preserves_only_requested_extra_descriptor(self):
        with ExitStack() as stack:
            extra_fds = tuple(stack.enter_context(open("/dev/null", "rb")).fileno() for _ in range(3))
            kept = extra_fds[1]
            command = (
                "import os, sys; "
                "print(*(fd for fd in map(int, sys.argv[1:]) "
                "if os.path.exists(f'/proc/self/fd/{fd}')))"
            )
            with launch(
                CYDO, "sandbox-init", "--keep-fd", str(kept), "--",
                sys.executable, "-c", command, *(str(fd) for fd in (0, 1, 2, *extra_fds)),
                pass_fds=extra_fds,
            ) as process:
                stdout, stderr = process.communicate(timeout=HANG_TIMEOUT)
                self.assertEqual(process.returncode, 0, stderr.decode(errors="replace"))
                self.assertEqual(stdout.decode().split(), ["0", "1", "2", str(kept)])

    def test_keep_fd_conflicts_with_exec_status_fd(self):
        with open("/dev/null", "wb") as keep, open("/dev/null", "wb") as status, launch(
            CYDO, "sandbox-init", "--keep-fd", str(keep.fileno()),
            "--exec-status-fd", str(status.fileno()), "--",
            sys.executable, "-c", "print('agent ran')", pass_fds=(keep.fileno(), status.fileno()),
        ) as process:
            stdout, stderr = process.communicate(timeout=HANG_TIMEOUT)
            self.assertGreater(process.returncode, 0, stderr.decode(errors="replace"))
            self.assertIn(b"--keep-fd", stderr)
            self.assertIn(b"--exec-status-fd", stderr)
            self.assertEqual(stdout, b"")

    def test_closed_keep_fd_rejects_launch(self):
        # Popen closes extra descriptors when pass_fds is empty.
        with launch(
            CYDO, "sandbox-init", "--keep-fd", "99", "--",
            sys.executable, "-c", "print('agent ran')",
        ) as process:
            stdout, stderr = process.communicate(timeout=HANG_TIMEOUT)
            self.assertEqual(process.returncode, 1, stderr.decode(errors="replace"))
            self.assertIn(b"sandbox-init: keep-fd", stderr)
            self.assertEqual(stdout, b"")


class ExecStatusTests(unittest.TestCase):
    @contextmanager
    def launch_with_status(self, wrapper, *command, pass_status_fd_to_command=False, pass_fds=()):
        read_fd, write_fd = os.pipe()
        if pass_status_fd_to_command:
            command = (*command, str(write_fd))
        with os.fdopen(read_fd, "rb", buffering=0) as status_pipe:
            with os.fdopen(write_fd, "wb") as writer:
                with launch(
                    *wrapper, CYDO, "sandbox-init", "--exec-status-fd", str(write_fd),
                    "--", *command, pass_fds=(write_fd, *pass_fds),
                ) as process:
                    writer.close()
                    yield process, status_pipe

    def assert_status(self, pipe, expected):
        status = b""
        deadline = time.monotonic() + HANG_TIMEOUT
        while True:
            readable, _, _ = select.select([pipe], [], [], max(0, deadline - time.monotonic()))
            self.assertTrue(readable, "exec status pipe did not reach EOF")
            chunk = pipe.read(len(expected) + 1 - len(status))
            if not chunk:
                break
            status += chunk
            self.assertLessEqual(len(status), len(expected), f"unexpected status bytes: {status!r}")
        self.assertEqual(status, expected)

    def test_missing_command_reports_enoent(self):
        command = "/cydo-test-nonexistent-command"
        for form, wrapper in LAUNCH_FORMS.items():
            with self.subTest(form=form), self.launch_with_status(wrapper, command) as (
                process, pipe,
            ):
                self.assert_status(pipe, struct.pack("i", errno.ENOENT))
                _, stderr = process.communicate(timeout=HANG_TIMEOUT)
                self.assertEqual(process.returncode, 127, stderr.decode(errors="replace"))
                self.assertIn(command.encode(), stderr)

    def test_unset_and_empty_path_search_different_directories(self):
        with tempfile.TemporaryDirectory() as directory:
            bare_name = "cydo-path-test-agent"
            command = Path(directory) / bare_name
            command.write_text("#!/bin/sh\nexit 42\n")
            command.chmod(0o755)
            clean_env = ("env", "-i", "-C", directory)
            for arguments, name, expected_status, expected_errno in (
                (clean_env, "sh", 0, None),
                (clean_env, bare_name, 127, errno.ENOENT),
                ((*clean_env, "PATH="), bare_name, 42, None),
                ((*clean_env, "PATH="), "true", 127, errno.ENOENT),
            ):
                with self.subTest(arguments=arguments, command=name), self.launch_with_status(
                    arguments, name,
                ) as (process, pipe):
                    expected = b"" if expected_errno is None else struct.pack("i", expected_errno)
                    self.assert_status(pipe, expected)
                    _, stderr = process.communicate(timeout=HANG_TIMEOUT)
                    self.assertEqual(process.returncode, expected_status, stderr.decode(errors="replace"))

    def test_path_search_continues_after_permission_denied(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            blocked = root / "blocked"
            blocked.mkdir()
            bare_name = "cydo-path-test-agent"
            (blocked / bare_name).write_text("#!/bin/sh\nexit 1\n")
            (blocked / bare_name).chmod(0o644)
            command = root / bare_name
            command.write_text("#!/bin/sh\nexit 42\n")
            command.chmod(0o755)

            # The empty component at the end searches the working directory.
            wrapper = ("env", "-i", "-C", directory, f"PATH={blocked}:")
            with self.launch_with_status(wrapper, bare_name) as (process, pipe):
                self.assert_status(pipe, b"")
                _, stderr = process.communicate(timeout=HANG_TIMEOUT)
                self.assertEqual(process.returncode, 42, stderr.decode(errors="replace"))

    def test_path_search_skips_oversized_component(self):
        with tempfile.TemporaryDirectory() as directory:
            command = Path(directory) / "later-only"
            command.write_text("#!/bin/sh\nexit 42\n")
            command.chmod(0o755)
            oversized = "/" * 4096
            wrapper = ("env", "-i", f"PATH={oversized}:{directory}")
            with self.launch_with_status(wrapper, command.name) as (process, pipe):
                self.assert_status(pipe, b"")
                _, stderr = process.communicate(timeout=HANG_TIMEOUT)
                self.assertEqual(process.returncode, 42, stderr.decode(errors="replace"))

    def test_non_executable_file_reports_eacces(self):
        with tempfile.TemporaryDirectory() as directory:
            command = Path(directory) / "agent"
            command.write_text("#!/bin/sh\nexit 0\n")
            command.chmod(0o644)
            for form, wrapper in LAUNCH_FORMS.items():
                with self.subTest(form=form), self.launch_with_status(wrapper, command) as (
                    process, pipe,
                ):
                    self.assert_status(pipe, struct.pack("i", errno.EACCES))
                    _, stderr = process.communicate(timeout=HANG_TIMEOUT)
                    self.assertEqual(process.returncode, 127, stderr.decode(errors="replace"))

    def test_executable_without_shebang_reports_enoexec(self):
        with tempfile.TemporaryDirectory() as directory:
            command = Path(directory) / "agent"
            command.write_text("exit 42\n")
            command.chmod(0o755)
            for form, wrapper in LAUNCH_FORMS.items():
                with self.subTest(form=form), self.launch_with_status(wrapper, command) as (
                    process, pipe,
                ):
                    self.assert_status(pipe, struct.pack("i", errno.ENOEXEC))
                    _, stderr = process.communicate(timeout=HANG_TIMEOUT)
                    self.assertEqual(process.returncode, 127, stderr.decode(errors="replace"))

    def test_success_closes_status_fd_while_agent_is_running(self):
        for form, wrapper in LAUNCH_FORMS.items():
            with self.subTest(form=form), self.launch_with_status(
                wrapper, sys.executable, __file__, "--agent", "report_pid_and_check_status_fd",
                pass_status_fd_to_command=True,
            ) as (process, pipe):
                self.assert_status(pipe, b"")
                stdout, stderr = process.communicate(b"x", timeout=HANG_TIMEOUT)
                self.assertEqual(process.returncode, 0, stderr.decode(errors="replace"))
                pid = int(stdout)
                if form in ("direct", "env"):
                    self.assertEqual(pid, process.pid)

    def test_status_eof_means_one_sigterm_reaches_the_command(self):
        for form, wrapper in LAUNCH_FORMS.items():
            with self.subTest(form=form), ExitStack() as stack:
                pass_fds = ()
                report = writer = None
                if wrapper and wrapper[0] == "bwrap":
                    read_fd, write_fd = os.pipe()
                    report = stack.enter_context(os.fdopen(read_fd, "rb"))
                    writer = stack.enter_context(os.fdopen(write_fd, "wb"))
                    wrapper = ("bwrap", "--info-fd", str(write_fd), *wrapper[1:])
                    pass_fds = (write_fd,)

                process, pipe = stack.enter_context(self.launch_with_status(
                    wrapper, sys.executable, "-c", "import sys; sys.stdin.buffer.read(1)",
                    pass_fds=pass_fds,
                ))
                if report is not None:
                    writer.close()
                    deadline = time.monotonic() + HANG_TIMEOUT
                    report_data = bytearray()
                    while True:
                        remaining = max(0, deadline - time.monotonic())
                        readable, _, _ = select.select([report], [], [], remaining)
                        self.assertTrue(readable, "bwrap report pipe did not reach EOF")
                        chunk = report.read1(4096)
                        if not chunk:
                            break
                        report_data.extend(chunk)
                    target = json.loads(report_data)["child-pid"]
                    expected = 128 + signal.SIGTERM
                else:
                    target = process.pid
                    expected = -signal.SIGTERM

                self.assert_status(pipe, b"")
                pidfd = os.pidfd_open(target)
                try:
                    signal.pidfd_send_signal(pidfd, signal.SIGTERM)
                finally:
                    os.close(pidfd)
                self.assertEqual(process.wait(timeout=HANG_TIMEOUT), expected)

    def test_exit_127_after_successful_exec_has_no_errno(self):
        for form, wrapper in LAUNCH_FORMS.items():
            with self.subTest(form=form), self.launch_with_status(
                wrapper, sys.executable, "-c", "raise SystemExit(127)",
            ) as (process, pipe):
                self.assert_status(pipe, b"")
                _, stderr = process.communicate(timeout=HANG_TIMEOUT)
                self.assertEqual(process.returncode, 127, stderr.decode(errors="replace"))

    def test_closed_status_fd_rejects_launch(self):
        # Popen closes extra descriptors when pass_fds is empty.
        with launch(
            CYDO, "sandbox-init", "--exec-status-fd", "99", "--",
            sys.executable, "-c", "print('agent ran')",
        ) as process:
            stdout, stderr = process.communicate(timeout=HANG_TIMEOUT)
            self.assertEqual(process.returncode, 1, stderr.decode(errors="replace"))
            self.assertIn(b"sandbox-init: exec-status-fd", stderr)
            self.assertEqual(stdout, b"")


if __name__ == "__main__":
    if sys.argv[1] == "--agent":
        globals()[sys.argv[2]]()
    else:
        CYDO = sys.argv.pop(1)
        unittest.main(verbosity=2)
