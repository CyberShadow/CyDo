// Diagnostic getaddrinfo recorder for the e2e backend.
//
// Loaded with LD_PRELOAD into the CyDo backend in Nix e2e cells only. On a
// successful lookup it emits no diagnostics. On a failed lookup it
// prints, synchronously to stderr, the return code, errno and h_errno
// captured immediately after the real call, plus process and resolver-file
// state, then a diagnostic re-lookup whose result is discarded. The
// original return code is always returned unchanged.

#define _GNU_SOURCE
#include <dirent.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

#define TAG "CYDO-GAI-RECORDER: [tid=%d seq=%llu] "

struct record_id
{
	pid_t tid;
	unsigned long long seq;
};

static _Atomic unsigned long long record_sequence;

typedef int (*getaddrinfo_fn)(const char *, const char *, const struct addrinfo *, struct addrinfo **);
static getaddrinfo_fn real_getaddrinfo;

static void print_escaped(const char *text, size_t length)
{
	for (size_t i = 0; i < length; i++)
	{
		unsigned char c = text[i];
		if (c < 0x20 || c >= 0x7f)
			fprintf(stderr, "\\x%02x", (unsigned int)c);
		else
			fputc(c, stderr);
	}
}

static void print_escaped_string(const char *text)
{
	print_escaped(text, strlen(text));
}

__attribute__((constructor)) static void recorder_init(void)
{
	real_getaddrinfo = (getaddrinfo_fn)dlsym(RTLD_NEXT, "getaddrinfo");
	if (!real_getaddrinfo)
	{
		fputs("CYDO-GAI-RECORDER: dlsym(getaddrinfo) failed: ", stderr);
		print_escaped_string(dlerror());
		fputc('\n', stderr);
		abort();
	}
	// Record only the backend itself, not the processes it spawns.
	unsetenv("LD_PRELOAD");
}

struct io_snapshot
{
	int error; // 0 when the read succeeded
	ssize_t bytes;
	char text[512];
};

// Raw open/read/close: no allocation, nothing left open across the call.
static void snapshot_thread_io(struct io_snapshot *s)
{
	int fd = syscall(SYS_openat, AT_FDCWD, "/proc/thread-self/io", O_RDONLY | O_CLOEXEC, 0);
	if (fd < 0)
	{
		s->error = errno;
		s->bytes = 0;
		s->text[0] = 0;
		return;
	}
	ssize_t n = syscall(SYS_read, fd, s->text, sizeof s->text - 1);
	s->error = n < 0 ? errno : 0;
	s->bytes = n < 0 ? 0 : n;
	s->text[s->bytes] = 0;
	syscall(SYS_close, fd);
}

static long long io_field(const struct io_snapshot *s, const char *name)
{
	const char *p = strstr(s->text, name);
	return p ? atoll(p + strlen(name)) : -1;
}

static long long elapsed_us(const struct timespec *a, const struct timespec *b)
{
	return (b->tv_sec - a->tv_sec) * 1000000LL + (b->tv_nsec - a->tv_nsec) / 1000;
}

struct call_record
{
	int ret, err, herr;
	long long us;
	struct io_snapshot before, after;
};

static int recorded_call(const char *node, const char *service, const struct addrinfo *hints,
	struct addrinfo **res, struct call_record *r)
{
	struct timespec t0, t1;
	snapshot_thread_io(&r->before);
	if (clock_gettime(CLOCK_MONOTONIC, &t0) != 0)
		abort();
	errno = 0;
	h_errno = 0;
	r->ret = real_getaddrinfo(node, service, hints, res);
	r->err = errno;
	r->herr = h_errno;
	if (clock_gettime(CLOCK_MONOTONIC, &t1) != 0)
		abort();
	snapshot_thread_io(&r->after);
	r->us = elapsed_us(&t0, &t1);
	return r->ret;
}

static void print_record(struct record_id id, const char *label, const struct call_record *r)
{
	flockfile(stderr);
	fprintf(stderr, TAG "%s ret=%d (", id.tid, id.seq, label, r->ret);
	print_escaped_string(gai_strerror(r->ret));
	fprintf(stderr, ") errno=%d (", r->err);
	print_escaped_string(strerror(r->err));
	fprintf(stderr, ") h_errno=%d (", r->herr);
	print_escaped_string(hstrerror(r->herr));
	fprintf(stderr, ") elapsed_us=%lld\n", r->us);
	funlockfile(stderr);
	if (r->before.error || r->after.error)
	{
		fprintf(stderr, TAG "%s thread-io unavailable errno=%d/%d\n",
			id.tid, id.seq, label, r->before.error, r->after.error);
		return;
	}
	// The first snapshot's read is itself counted between snapshots.
	fprintf(stderr, TAG "%s thread-io rchar_delta=%lld syscr_delta=%lld\n",
		id.tid, id.seq, label, io_field(&r->after, "rchar: ") - io_field(&r->before, "rchar: ") - r->before.bytes,
		io_field(&r->after, "syscr: ") - io_field(&r->before, "syscr: ") - 1);
}

static void print_file_error(struct record_id id, const char *path, const char *operation, int error)
{
	flockfile(stderr);
	fprintf(stderr, TAG "file %s %s errno=%d (", id.tid, id.seq, path, operation, error);
	print_escaped_string(strerror(error));
	fputs(")\n", stderr);
	funlockfile(stderr);
}

static void dump_file(struct record_id id, const char *path, size_t limit)
{
	struct stat st;
	if (stat(path, &st) != 0)
	{
		print_file_error(id, path, "stat", errno);
		return;
	}
	fprintf(stderr, TAG "file %s mode=%o uid=%u size=%lld mtime=%lld.%09ld\n", id.tid, id.seq, path,
		st.st_mode, st.st_uid, (long long)st.st_size, (long long)st.st_mtim.tv_sec, st.st_mtim.tv_nsec);
	if (!S_ISREG(st.st_mode))
		return;
	int fd = open(path, O_RDONLY | O_CLOEXEC);
	if (fd < 0)
	{
		print_file_error(id, path, "open", errno);
		return;
	}
	char buf[4096];
	ssize_t n = read(fd, buf, limit < sizeof buf ? limit : sizeof buf);
	int read_errno = errno;
	close(fd);
	if (n < 0)
	{
		print_file_error(id, path, "read", read_errno);
		return;
	}
	// One greppable line per file line.
	for (char *line = buf, *end = buf + n; line < end;)
	{
		char *nl = memchr(line, '\n', end - line);
		size_t len = (nl ? nl : end) - line;
		flockfile(stderr);
		fprintf(stderr, TAG "file %s | ", id.tid, id.seq, path);
		print_escaped(line, len);
		fputc('\n', stderr);
		funlockfile(stderr);
		line = nl ? nl + 1 : end;
	}
	if (n < st.st_size)
		fprintf(stderr, TAG "file %s truncated: showed %zd of %lld bytes\n",
			id.tid, id.seq, path, n, (long long)st.st_size);
}

static void dump_state(struct record_id id)
{
	DIR *d = opendir("/proc/self/fd");
	if (d)
	{
		int count = 0;
		while (readdir(d))
			count++;
		closedir(d);
		fprintf(stderr, TAG "fds open=%d (incl. . .. and the dir fd)\n", id.tid, id.seq, count);
	}
	else
	{
		int error = errno;
		flockfile(stderr);
		fprintf(stderr, TAG "fds opendir errno=%d (", id.tid, id.seq, error);
		print_escaped_string(strerror(error));
		fputs(")\n", stderr);
		funlockfile(stderr);
	}
	struct rlimit rl;
	if (getrlimit(RLIMIT_NOFILE, &rl) == 0)
		fprintf(stderr, TAG "rlimit nofile soft=%llu hard=%llu\n",
		id.tid, id.seq, (unsigned long long)rl.rlim_cur, (unsigned long long)rl.rlim_max);

	dump_file(id, "/etc/hosts", 4096);
	dump_file(id, "/etc/nsswitch.conf", 4096);
	dump_file(id, "/etc/resolv.conf", 4096);
	dump_file(id, "/etc/host.conf", 4096);
	dump_file(id, "/var/run/nscd/socket", 0);
	dump_file(id, "/proc/sys/fs/file-nr", 4096);
	dump_file(id, "/proc/self/limits", 4096);
	dump_file(id, "/proc/self/status", 4096);
	dump_file(id, "/proc/self/cgroup", 4096);
	dump_file(id, "/proc/pressure/memory", 4096);
	dump_file(id, "/sys/fs/cgroup/memory.events", 4096);
	dump_file(id, "/sys/fs/cgroup/memory.max", 4096);
	dump_file(id, "/sys/fs/cgroup/memory.current", 4096);
	static const char *const vars[] = { "LOCALDOMAIN", "RES_OPTIONS", "HOSTALIASES", "LD_LIBRARY_PATH" };
	for (size_t i = 0; i < sizeof vars / sizeof *vars; i++)
	{
		const char *v = getenv(vars[i]);
		flockfile(stderr);
		fprintf(stderr, TAG "env %s=", id.tid, id.seq, vars[i]);
		print_escaped_string(v ? v : "<unset>");
		fputc('\n', stderr);
		funlockfile(stderr);
	}
}

int getaddrinfo(const char *node, const char *service, const struct addrinfo *hints, struct addrinfo **res)
{
	struct call_record first;
	if (recorded_call(node, service, hints, res, &first) == 0)
	{
		errno = first.err;
		h_errno = first.herr;
		return 0;
	}

	int old_cancel_state;
	pthread_setcancelstate(PTHREAD_CANCEL_DISABLE, &old_cancel_state);
	struct record_id id = {
		.tid = gettid(),
		.seq = atomic_fetch_add_explicit(&record_sequence, 1, memory_order_relaxed) + 1,
	};
	flockfile(stderr);
	fprintf(stderr, TAG "call node=", id.tid, id.seq);
	print_escaped_string(node ? node : "<null>");
	fputs(" service=", stderr);
	print_escaped_string(service ? service : "<null>");
	fprintf(stderr, " family=%d flags=%#x socktype=%d protocol=%d\n",
		hints ? hints->ai_family : -1, hints ? hints->ai_flags : -1,
		hints ? hints->ai_socktype : -1, hints ? hints->ai_protocol : -1);
	funlockfile(stderr);
	print_record(id, "first", &first);
	dump_state(id);

	// Diagnostic only: tells a persistent condition from a transient one.
	// The result is discarded; the caller gets the first call's result.
	struct call_record again;
	struct addrinfo *again_res = NULL;
	if (recorded_call(node, service, hints, &again_res, &again) == 0)
		freeaddrinfo(again_res);
	print_record(id, "relookup", &again);
	fprintf(stderr, TAG "end\n", id.tid, id.seq);
	pthread_setcancelstate(old_cancel_state, NULL);
	errno = first.err;
	h_errno = first.herr;
	return first.ret;
}
