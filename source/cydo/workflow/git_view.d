module cydo.workflow.git_view;

import core.time : Duration, MonoTime, msecs, seconds;
import std.algorithm : canFind, countUntil, startsWith;
import std.conv : to;
import std.encoding : sanitize;
import std.exception : enforce;
import std.path : isAbsolute;
import std.process : Config, environment, ProcessPipes, Redirect, tryWait, wait;
version (unittest) import std.process : execute, pipeProcess;
import cydo.foundation.host_process : pipeDetached;
import std.range : empty;
import std.string : representation, split, strip, toLower;
import std.typecons : Nullable;

import cydo.foundation.json : jsonParse, toJson;
import ae.utils.promise : Promise;
import cydo.protocol : GitChangedFile, GitChangeStatus, GitCommitView, GitDiffHunk, GitFileDiff,
	GitFileDiffKind, GitFileTexts, GitMessageReference, GitPerson, GitCommitSubjectsRequest, GitCommitSubjects,
	GitCommitSubject, GitReferenceStatus;
import cydo.runtime.launch.sandbox : cydoBinaryPath, resolveExecutablePath;
import cydo.workflow.sessions.task_runner : SandboxedCommandResult;
import cydo.workflow.show : showMaxBytes;

private enum maxCommitObjectBytes = 1024 * 1024;
private enum maxDiffBytes = 1024 * 1024;
private enum maxTextBytes = 256 * 1024;
private enum maxChangedFiles = 1000;
private enum maxMessageCandidates = 64;
private enum maxBatchReferences = 64;
private enum maxBatchRepositories = 16;
enum maxGitSubjectsBodyBytes = 256 * 1024;
private enum emptyTree = "4b825dc642cb6eb9a060e54bf8d69288fbee4904";
private enum zeroOid = "0000000000000000000000000000000000000000";
private enum maxGitDiagnostics = 64 * 1024;
private enum gitDeadline = 60.seconds;
private enum unsupportedFormat = "SHA-256 repositories are not supported yet";

private string[string] hardenedGitEnvironment()
{
	return [
		"PATH": environment.get("PATH", ""),
		"LC_ALL": "C",
		"GIT_CONFIG_NOSYSTEM": "1",
		"GIT_CONFIG_GLOBAL": "/dev/null",
		"GIT_NO_LAZY_FETCH": "1",
		"GIT_OPTIONAL_LOCKS": "0",
		"GIT_TERMINAL_PROMPT": "0",
		"GIT_PROTOCOL_FROM_USER": "0",
		"GIT_ALLOW_PROTOCOL": "",
	];
}

private string[] gitAt(string gitPath, string repository)
{
	return [gitPath, "--no-pager", "-C", repository, "-c", "core.fsmonitor=",
		"-c", "core.hooksPath=/dev/null", "-c", "core.quotePath=true",
		"-c", "diff.suppressBlankEmpty=false", "-c", "format.pretty=format:"];
}

// Content config comes from the repository. These flags pin the wire format.
private enum diffFormat = ["--no-ext-diff", "--no-color", "--no-relative", "--submodule=short"];
// Git 2.31 can simplify a path-filtered merge against either parent.
private enum showFormat = ["--no-show-signature", "--format=", "--first-parent", "--diff-merges=first-parent"];
private enum patchFormat = ["--full-index", "--src-prefix=a/", "--dst-prefix=b/", "-O/dev/null", "-p"];

private class GitRepositoryFailure : Exception
{
	this(string reason) { super(reason); }
}

private class GitTimeout : GitRepositoryFailure
{
	this() { super("git timed out"); }
}

private class GitOutputLimit : Exception
{
	this(string reason = "git output exceeds its byte limit") { super(reason); }
}

private class GitMalformed : Exception
{
	this(string reason) { super(reason); }
}

private class GitEndOfOutput : Exception
{
	this() { super("end of git output"); }
}

private void requireFormat(bool valid, lazy string reason)
{
	if (!valid)
		throw new GitMalformed(reason);
}

private final class GitProcess
{
	private ProcessPipes pipes;
	private int group;
	private Duration timeout;
	private MonoTime deadline;
	private string buffered;
	private bool eof;
	private bool stderrEof;
	private string pendingInput;
	private bool inputClosing;
	private bool inputClosed;
	private size_t tokensRead;
	private int status;
	private bool canned;
	private string failureMessage;
	private char[maxGitDiagnostics] diagnosticRing;
	private size_t diagnosticEnd;
	private size_t diagnosticLength;

	this(string[] command, string failureMessage, Duration timeout = gitDeadline)
	{
		import core.sys.posix.fcntl : fcntl, F_GETFL, F_SETFL, O_NONBLOCK;
		import std.exception : errnoEnforce;
		pipes = pipeDetached(command, Redirect.stdin | Redirect.stdout | Redirect.stderr, hardenedGitEnvironment(),
			Config.newEnv);
		group = pipes.pid.processID;
		scope (failure) close();
		this.timeout = timeout;
		this.failureMessage = failureMessage;
		auto fd = pipes.stdin.fileno;
		auto flags = fcntl(fd, F_GETFL);
		errnoEnforce(flags >= 0, "reading git pipe flags");
		errnoEnforce(fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0, "setting git pipe flags");
		beginOperation();
	}

	void beginOperation()
	{
		deadline = MonoTime.currTime + timeout;
	}

	version (unittest) this(string fixture, int status = 0)
	{
		buffered = fixture;
		eof = true;
		canned = true;
		inputClosed = true;
		this.status = status;
		failureMessage = "git fixture failed";
	}

	private void terminateGroup()
	{
		import core.stdc.errno : errno, ECHILD, EINTR;
		import core.sys.posix.signal : kill, SIGKILL;
		import core.sys.posix.sys.wait : waitpid;
		import std.exception : errnoEnforce;
		if (!group)
			return;
		kill(-group, SIGKILL);
		wait(pipes.pid);
		int status;
		int child;
		do
			child = waitpid(-group, &status, 0);
		while (child > 0 || (child < 0 && errno == EINTR));
		errnoEnforce(child < 0 && errno == ECHILD, "reaping git process group");
		group = 0;
	}

	void close()
	{
		if (canned)
			return;
		terminateGroup();
		pipes.stdin.close();
		pipes.stdout.close();
		pipes.stderr.close();
	}

	private void saveDiagnostics(const(char)[] data)
	{
		import std.algorithm : min;
		auto first = min(data.length, diagnosticRing.length - diagnosticEnd);
		diagnosticRing[diagnosticEnd .. diagnosticEnd + first] = data[0 .. first];
		diagnosticRing[0 .. data.length - first] = data[first .. $];
		diagnosticEnd = (diagnosticEnd + data.length) % diagnosticRing.length;
		diagnosticLength = min(diagnosticLength + data.length, diagnosticRing.length);
	}

	string diagnostics()
	{
		import std.algorithm : min;
		auto start = (diagnosticEnd + diagnosticRing.length - diagnosticLength) % diagnosticRing.length;
		auto first = min(diagnosticLength, diagnosticRing.length - start);
		auto data = diagnosticRing[start .. start + first] ~ diagnosticRing[0 .. diagnosticLength - first];
		return sanitize(data.idup).strip;
	}

	void send(string data)
	{
		assert(!inputClosing);
		if (!inputClosed)
			pendingInput ~= data;
	}

	private void closeInput()
	{
		inputClosing = true;
		if (!pendingInput.length && !inputClosed)
		{
			pipes.stdin.close();
			inputClosed = true;
		}
	}

	private void writeInput(int fd)
	{
		import core.stdc.errno : errno, EAGAIN, EPIPE, EINTR;
		import core.sys.posix.unistd : write;
		import std.exception : errnoEnforce;

		auto n = write(fd, pendingInput.ptr, pendingInput.length);
		if (n < 0 && (errno == EAGAIN || errno == EINTR))
			return;
		if (n < 0 && errno == EPIPE)
		{
			pendingInput = null;
			pipes.stdin.close();
			inputClosed = true;
			return;
		}
		errnoEnforce(n >= 0, "writing git input");
		pendingInput = pendingInput[n .. $];
		if (inputClosing)
			closeInput();
	}

	private Duration remaining()
	{
		auto duration = deadline - MonoTime.currTime;
		if (duration <= Duration.zero)
			throw new GitTimeout();
		return duration;
	}

	private bool pump(int milliseconds)
	{
		import core.stdc.errno : errno, EINTR;
		import core.sys.posix.poll : poll, pollfd, POLLIN, POLLOUT;
		import core.sys.posix.unistd : read;
		import std.exception : errnoEnforce;
		pollfd[3] descriptors = [pollfd(eof ? -1 : pipes.stdout.fileno, POLLIN, 0),
			pollfd(stderrEof ? -1 : pipes.stderr.fileno, POLLIN, 0),
			pollfd(pendingInput.empty ? -1 : pipes.stdin.fileno, POLLOUT, 0)];
		auto ready = poll(descriptors.ptr, descriptors.length, milliseconds);
		if (ready < 0 && errno == EINTR)
			return true;
		errnoEnforce(ready >= 0, "polling git output");
		foreach (i, descriptor; descriptors)
		{
			if (!descriptor.revents)
				continue;
			if (i == 2)
			{
				writeInput(descriptor.fd);
				continue;
			}
			char[8192] chunk;
			auto n = read(descriptor.fd, chunk.ptr, chunk.length);
			if (n < 0 && errno == EINTR)
				continue;
			errnoEnforce(n >= 0, "reading git output");
			if (i == 0)
			{
				eof = n == 0;
				buffered ~= chunk[0 .. n];
			}
			else
			{
				stderrEof = n == 0;
				saveDiagnostics(chunk[0 .. n]);
			}
		}
		return ready != 0;
	}

	private void fill()
	{
		if (!pump(cast(int) (remaining().total!"msecs" + 1)))
			throw new GitTimeout();
	}

	bool starts(string prefix)
	{
		while (buffered.length < prefix.length && !eof)
			fill();
		return buffered.startsWith(prefix);
	}

	string token(char separator, ref size_t budget)
	{
		while (true)
		{
			auto index = buffered.representation.countUntil(cast(ubyte) separator);
			if (index >= 0)
			{
				if (index + 1 > budget)
					throw new GitOutputLimit();
				budget -= index + 1;
				++tokensRead;
				auto value = buffered[0 .. index];
				buffered = buffered[index + 1 .. $];
				return value;
			}
			if (buffered.length > budget)
				throw new GitOutputLimit();
			if (eof)
			{
				requireFormat(buffered.empty, "truncated git output");
				throw new GitEndOfOutput();
			}
			fill();
		}
	}

	string line(ref size_t budget)
	{
		return token('\n', budget);
	}

	string batchBody(size_t length)
	{
		while (buffered.length <= length && !eof)
			fill();
		requireFormat(buffered.length > length && buffered[length] == '\n',
			"malformed git cat-file body");
		auto body = buffered[0 .. length];
		buffered = buffered[length + 1 .. $];
		return body;
	}

	T record(T)(scope T delegate() read)
	{
		auto start = tokensRead;
		try
			return read();
		catch (GitEndOfOutput e)
		{
			requireFormat(start == tokensRead, "truncated git output");
			throw e;
		}
	}

	bool done()
	{
		while (!buffered.length && !eof)
			fill();
		return !buffered.length;
	}

	private void classifyExit(bool missingRecord)
	{
		if (!canned)
		{
			while (true)
			{
				auto result = tryWait(pipes.pid);
				if (result.terminated)
				{
					status = result.status;
					terminateGroup();
					while (pump(0))
						remaining();
					break;
				}
				remaining();
				pump(1);
			}
		}
		if (status != 0)
		{
			auto reason = diagnostics();
			throw new GitRepositoryFailure(reason.empty ? failureMessage
				: failureMessage ~ ": " ~ reason);
		}
		requireFormat(!missingRecord, "missing git output records");
	}

	void finish()
	{
		closeInput();
		requireFormat(done(), "unexpected git output");
		classifyExit(false);
		close();
	}

	void abandon()
	{
		close();
	}

	private void missingRecord()
	{
		closeInput();
		classifyExit(true);
	}
}

private T exchange(T)(GitProcess git, scope T delegate() parse)
{
	try
		return parse();
	catch (GitEndOfOutput)
	{
		git.missingRecord();
		assert(0);
	}
}

private T collect(T)(string[] command, string failure, scope T delegate(GitProcess) parse,
	string input = null, Duration timeout = gitDeadline)
{
	auto git = new GitProcess(command, failure, timeout);
	scope (exit) git.close();
	git.send(input);
	git.closeInput();
	auto result = exchange(git, () => parse(git));
	git.finish();
	return result;
}

string sandboxGitPath()
{
	auto path = resolveExecutablePath("git", null);
	enforce(path.length, "git is not on PATH in this task's sandbox");
	return path;
}

private void parseGitVersion(string output)
{
	import std.regex : ctRegex, matchAll;
	auto result = output.strip.matchAll(ctRegex!(r"^git version ([0-9]+)\.([0-9]+)(?:\..+)?$")).front;
	requireFormat(!result.empty, "unrecognised `git version` output: " ~ output);
	const major = result[1].to!uint;
	const minor = result[2].to!uint;
	enforce(major > 2 || (major == 2 && minor >= 31),
		output.strip ~ " is older than 2.31, the oldest version CyDo reads commits with");
}

private void checkGitVersion(string gitPath)
{
	version (linux)
	{
		import core.sys.linux.sys.prctl : prctl, PR_SET_CHILD_SUBREAPER;
		import std.exception : errnoEnforce;
		errnoEnforce(prctl(PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0) == 0, "enabling Git child reaping");
	}
	collect([gitPath, "version"], "git version failed", (GitProcess git) {
		size_t budget = 4096;
		auto line = git.line(budget);
		parseGitVersion(line);
		return line;
	});
}

private bool isLowerHex(string text)
{
	import std.algorithm : all;
	return text.all!(c => (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'));
}

void validateGitReference(string hash, string[] repositories)
{
	enforce(((hash.length >= 4 && hash.length <= 40) || hash.length == 64) && isLowerHex(hash),
		"expected a lowercase hexadecimal git reference of 4–40 or 64 digits");
	enforce(repositories.length >= 1 && repositories.length <= 8, "expected 1–8 repositories");
	foreach (repo; repositories)
		validateRepository(repo);
}

private void validateRepository(string repo)
{
	enforce(repo.isAbsolute && repo.length <= 4096 && !repo.representation.canFind(cast(ubyte) 0),
		"repository must be an absolute path of at most 4096 bytes without NUL");
}

void validateGitCommitFile(GitCommitFileQuery query)
{
	validateRepository(query.repository);
	enforce(isOid(query.commit), "expected a full lowercase SHA-1 commit hash");
	void validatePath(string value)
	{
		enforce(value.length && !value.isAbsolute && !value.representation.canFind(cast(ubyte) 0),
			"expected a non-empty relative git path without NUL");
	}
		validatePath(query.path);
	validatePair(query.oldMode, query.newMode, query.oldOid, query.newOid);
	if (query.oldPath !is null)
	{
		validatePath(query.oldPath);
		enforce(query.oldMode != "000000" && query.newMode != "000000",
			"a rename or copy requires both sides");
	}
}

private enum ResolutionKind
{
	unsupportedObjectFormat,
	missing,
	ambiguous,
	notACommit,
	tooLarge,
	commit,
}

private struct ParsedCommit
{
	string[] parents;
	GitPerson author;
	GitPerson committer;
	string subject;
	string body;
}

private struct Resolution
{
	ResolutionKind kind;
	string reason;
	string oid;
}

private bool isOid(string text)
{
	return text.length == 40 && isLowerHex(text);
}

private bool isDecimal(string text)
{
	import std.algorithm : all;
	return text.length && text.representation.all!(c => c >= '0' && c <= '9');
}

private T parseGitNumber(T)(string text)
{
	requireFormat(isDecimal(text) && (text.length == 1 || text[0] != '0'), "malformed git number");
	T result;
	foreach (c; text)
	{
		auto digit = c - '0';
		requireFormat(result <= (T.max - digit) / 10, "git number out of range");
		result = cast(T) (result * 10 + digit);
	}
	return result;
}

private struct ObjectReply
{
	string oid;
	string type;
	size_t size;
}

private ObjectReply parseObjectReply(string query, string line)
{
	auto tokens = line.split(' ');
	if (tokens.length == 2 && tokens[0] == query && tokens[1] == "missing")
		return ObjectReply();
	requireFormat(tokens.length == 3 && isOid(tokens[0]) && tokens[0] != zeroOid,
		"malformed git cat-file header");
	auto oid = tokens[0];
	auto type = tokens[1];
	requireFormat(["commit", "tree", "blob", "tag"].canFind(type), "unexpected git cat-file type");
	requireFormat(query.length == 40 ? oid == query : type == query[42 .. $ - 1],
		"unexpected git cat-file reply for " ~ query);
	return ObjectReply(oid, type, parseGitNumber!size_t(tokens[2]));
}

private string[][string] parseCandidates(GitProcess git, string[] prefixes)
{
	size_t budget = 4 * 1024 * 1024;
	bool[string] seen;
	string[][string] candidates;
	try
		while (!git.done())
		{
			auto oid = git.line(budget);
			requireFormat(isOid(oid) && oid != zeroOid, "malformed git disambiguate object ID");
			if (oid in seen)
				continue;
			seen[oid] = true;
			bool matched;
			foreach (prefix; prefixes)
				if (oid.startsWith(prefix))
				{
					candidates[prefix] ~= oid;
					matched = true;
				}
			requireFormat(matched, "unexpected git disambiguate object ID");
		}
	catch (GitOutputLimit)
		throw new GitOutputLimit("too many objects match");
	return candidates;
}

private string peelSuffix(string hint)
{
	return hint == "committish" ? "^{commit}" : hint == "treeish" ? "^{tree}" : "";
}

private string chooseByHint(string[] candidates, string hint, ObjectReply[string] replies)
{
	if (candidates.length == 1)
		return candidates[0];
	if (candidates.empty || hint == "none")
		return null;
	auto suffix = peelSuffix(hint);
	string winner;
	foreach (oid; candidates)
	{
		auto reply = replies[oid ~ suffix];
		if (suffix.empty ? reply.type != hint : reply.oid.empty)
			continue;
		if (!winner.empty)
			return null;
		winner = oid;
	}
	return winner;
}

private final class RepositoryObjects
{
	private GitProcess process;
	private string[] command;
	private string hint;
	private Duration timeout;
	bool mailmap;

	this(string gitPath, string repository, Duration timeout = gitDeadline)
	{
		command = gitAt(gitPath, repository);
		this.timeout = timeout;
		auto format = collect(command ~ ["rev-parse", "--show-object-format"],
			"git could not open the repository", (GitProcess git) {
				size_t budget = 4096;
				auto line = git.line(budget);
				requireFormat(line == "sha1" || line == "sha256", "unrecognised git object format");
				return line;
			}, timeout: timeout);
		if (format == "sha256")
			return;
		mailmap = readMailmap(command, timeout);
		process = new GitProcess(command ~ ["cat-file", "--batch-check"], "git could not resolve objects", timeout);
	}

	Resolution[string] resolve(string[] names)
	{
		import std.array : join;
		Resolution[string] results;
		string[] prefixes;
		bool[string] seenNames;
		foreach (name; names)
		{
			if (process is null || name.length == 64)
				results[name] = Resolution(ResolutionKind.unsupportedObjectFormat, unsupportedFormat);
			else if (name.length < 40 && name !in seenNames)
				prefixes ~= name;
			seenNames[name] = true;
		}
		if (process is null)
			return results;
		string[][string] candidates;
		if (!prefixes.empty)
		{
			auto args = command ~ "rev-parse";
			foreach (prefix; prefixes)
				args ~= "--disambiguate=" ~ prefix;
			candidates = collect(args, "git could not enumerate object names",
				(GitProcess git) => parseCandidates(git, prefixes), timeout: timeout);
		}
		foreach (list; candidates)
			if (list.length > 1 && hint is null)
			{
				hint = collect(command ~ ["config", "--default=none", "--get", "core.disambiguate"],
					"git could not read core.disambiguate", (GitProcess git) {
						size_t budget = 4096;
						auto value = git.line(budget).toLower;
						requireFormat(["none", "commit", "tree", "blob", "committish", "treeish"].canFind(value),
							"unsupported core.disambiguate value");
						return value;
					}, timeout: timeout);
				break;
			}
		string[] queries;
		bool[string] seenQueries;
		void add(string query)
		{
			if (query !in seenQueries)
			{
				seenQueries[query] = true;
				queries ~= query;
			}
		}
		foreach (name; names)
		{
			if (name.length == 40)
				add(name);
			else if (auto list = name in candidates)
			{
				if (list.length > 1 && hint == "none")
					continue;
				foreach (oid; *list)
				{
					add(oid);
					if (list.length > 1 && !peelSuffix(hint).empty)
						add(oid ~ peelSuffix(hint));
				}
			}
		}
		ObjectReply[string] replies;
		if (!queries.empty)
		{
			process.beginOperation();
			process.send(queries.join("\n") ~ "\n");
			exchange(process, () {
				foreach (query; queries)
				{
					size_t budget = 128;
					replies[query] = parseObjectReply(query, process.line(budget));
				}
			});
		}
		foreach (name; names)
		{
			if (name in results)
				continue;
			auto list = name.length == 40 ? [name] : candidates.get(name, null);
			auto winner = chooseByHint(list, hint, replies);
			if (winner.empty && list.length > 1)
				results[name] = Resolution(ResolutionKind.ambiguous, name ~ " is ambiguous");
			else if (winner.empty || replies[winner].oid.empty)
				// Known limit: Git also reports some unreadable objects as missing.
				results[name] = Resolution(ResolutionKind.missing, "unknown object");
			else
			{
				auto reply = replies[winner];
				if (reply.type != "commit")
					results[name] = Resolution(ResolutionKind.notACommit, name ~ " is a " ~ reply.type ~ ", not a commit");
				else if (reply.size > maxCommitObjectBytes)
					results[name] = Resolution(ResolutionKind.tooLarge, name ~ " exceeds the 1 MiB commit object limit");
				else
					results[name] = Resolution(ResolutionKind.commit, null, winner);
			}
		}
		return results;
	}

	void finish()
	{
		if (process !is null)
		{
			process.beginOperation();
			process.finish();
		}
	}

	void close()
	{
		if (process !is null)
			process.close();
	}
}

private enum cardFields = "%H%x00%P%x00";

private bool readMailmap(string[] git, Duration timeout)
{
	return collect(git ~ ["config", "--type=bool", "--default=true", "--get", "log.mailmap"],
		"git could not read log.mailmap as a boolean", (GitProcess process) {
			size_t budget = 4096;
			auto value = process.line(budget);
			requireFormat(value == "true" || value == "false", "unexpected log.mailmap output");
			return value == "true";
		}, timeout: timeout);
}

private string[] parseCommitLog(GitProcess git, string[] oids, size_t fields, void delegate(string[]) validate)
{
	string[] values;
	foreach (oid; oids)
		git.record(() {
			size_t budget = 4 * 1024 * 1024;
			requireFormat(git.token('\0', budget) == oid, "unexpected git log object ID");
			foreach (i; 0 .. fields)
				values ~= git.token('\0', budget);
			if (validate !is null)
				validate(values[$ - fields .. $]);
		});
	return values;
}

private string[] readCommitLog(string gitPath, string repository, string[] oids, string format,
	size_t fields, Duration timeout = gitDeadline, void delegate(string[]) validate = null)
{
	import std.array : join;
	return collect(gitAt(gitPath, repository) ~ ["log", "--no-walk=unsorted", "--stdin", "-z",
		"--encoding=UTF-8", "--no-show-signature", "--no-notes", "--no-color", "--format=tformat:" ~ format, "--"],
		"git cannot format commit log for " ~ repository,
		(GitProcess git) => parseCommitLog(git, oids, fields, validate), oids.join("\n") ~ "\n", timeout);
}

private string wireText(string input)
{
	return input.length ? sanitize(input) : "";
}

private GitPerson logPerson(string[] fields)
{
	import std.regex : ctRegex, matchAll;
	// Known limit: Git emits expanded years, and this grammar rejects dates with five or more year digits.
	requireFormat(!fields[2].matchAll(ctRegex!(r"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:Z|[+-][0-9]{2}:[0-9]{2})$")).empty,
		"malformed git identity");
	return GitPerson(wireText(fields[0]), wireText(fields[1]), fields[2]);
}

private string[] parseParents(string field)
{
	if (field.empty)
		return null;
	auto parents = field.split(' ');
	foreach (parent; parents)
		requireFormat(isOid(parent) && parent != zeroOid, "malformed git parent ID");
	return parents;
}

private ParsedCommit readCardMetadata(string gitPath, string repository, string oid, bool mailmap)
{
	import std.string : stripRight;
	auto identity = mailmap ? "%aN%x00%aE%x00%aI%x00%cN%x00%cE%x00%cI"
		: "%an%x00%ae%x00%aI%x00%cn%x00%ce%x00%cI";
	ParsedCommit commit;
	readCommitLog(gitPath, repository, [oid], cardFields ~ identity ~ "%x00%s%x00%b", 9, validate: (fields) {
		commit = ParsedCommit(parseParents(fields[0]), logPerson(fields[1 .. 4]), logPerson(fields[4 .. 7]),
			wireText(fields[7]), wireText(fields[8].stripRight));
	});
	return commit;
}

private string[] messageHashCandidates(string text)
{
	import std.regex : ctRegex, matchAll;
	string[] candidates;
	bool[string] seen;
	foreach (match; text.matchAll(ctRegex!(r"(?<![0-9A-Za-z_])[0-9A-Fa-f]{7,40}(?![0-9A-Za-z_])")))
	{
		auto candidate = match.hit;
		if (candidate in seen)
			continue;
		seen[candidate] = true;
		candidates ~= candidate;
		if (candidates.length == maxMessageCandidates)
			break;
	}
	return candidates;
}

private struct ResolvedReference
{
	string repository;
	Resolution resolution;
}

private struct ReferenceWalk
{
	string[] repositories;
	string[] reasons;

	void reject(string repository, string reason)
	{
		reasons ~= repository ~ ": " ~ reason;
	}

	ResolvedReference resolve(scope Resolution delegate(string) lookup)
	{
		import std.array : join;

		while (repositories.length)
		{
			auto repository = repositories[0];
			repositories = repositories[1 .. $];
			try
			{
				auto result = lookup(repository);
				if (result.kind != ResolutionKind.missing && result.kind != ResolutionKind.unsupportedObjectFormat)
					return ResolvedReference(repository, result);
				reject(repository, result.reason);
			}
			catch (GitRepositoryFailure failure)
				reject(repository, failure.msg);
		}
		return ResolvedReference(null, Resolution(ResolutionKind.missing, reasons.join("\n")));
	}
}

private bool isMode(string mode)
{
	return ["000000", "100644", "100755", "120000", "160000"].canFind(mode);
}

private void validatePair(string oldMode, string newMode, string oldOid, string newOid, bool fromGit = false)
{
	auto shape = isMode(oldMode) && isMode(newMode) && isOid(oldOid) && isOid(newOid);
	auto consistent = (oldMode == "000000") == (oldOid == zeroOid)
		&& (newMode == "000000") == (newOid == zeroOid) && !(oldOid == zeroOid && newOid == zeroOid);
	enum shapeReason = "invalid git file mode or object ID";
	enum consistencyReason = "inconsistent git file mode and object ID";
	if (fromGit)
	{
		requireFormat(shape, shapeReason);
		requireFormat(consistent, consistencyReason);
	}
	else
	{
		enforce(shape, shapeReason);
		enforce(consistent, consistencyReason);
	}
}

private bool typeChanged(string oldMode, string newMode)
{
	return oldMode[0 .. 2] != newMode[0 .. 2];
}

private GitChangeStatus parseGitChangeStatus(string token)
{
	requireFormat(!token.empty, "missing diff-tree status");
	switch (token[0])
	{
		case 'R':
		case 'C':
			requireFormat(token.length == 4 && isDecimal(token[1 .. $]) && token[1 .. $] <= "100",
				"invalid diff-tree similarity score " ~ token);
			return token[0] == 'R' ? GitChangeStatus.renamed : GitChangeStatus.copied;
		default:
			requireFormat(token.length == 1, "unexpected diff-tree status " ~ token);
	}
	switch (token[0])
	{
		case 'A': return GitChangeStatus.added;
		case 'D': return GitChangeStatus.deleted;
		case 'M': return GitChangeStatus.modified;
		case 'T': return GitChangeStatus.type_changed;
		default: throw new GitMalformed("unexpected diff-tree status " ~ token);
	}
}

private GitChangedFile parseRawHeader(string header)
{
	requireFormat(header.startsWith(":"), "malformed raw git listing record");
	auto fields = header[1 .. $].split(' ');
	requireFormat(fields.length == 5, "malformed raw git listing record");
	validatePair(fields[0], fields[1], fields[2], fields[3], true);
	auto status = parseGitChangeStatus(fields[4]);
	requireFormat((status == GitChangeStatus.added) == (fields[0] == "000000")
		&& (status == GitChangeStatus.deleted) == (fields[1] == "000000"),
		"inconsistent git listing status and mode");
	if (fields[0] != "000000" && fields[1] != "000000")
		requireFormat((status == GitChangeStatus.type_changed) == typeChanged(fields[0], fields[1]),
			"inconsistent git listing type change");
	return GitChangedFile(status: status, old_mode: fields[0], new_mode: fields[1],
		old_oid: fields[2], new_oid: fields[3]);
}

private GitChangedFile[] parseDiffTreeListing(GitProcess git, size_t budget)
{
	GitChangedFile[] files;
	while (!git.done() && git.starts(":"))
		files ~= git.record(() {
			auto file = parseRawHeader(git.token('\0', budget));
			if (file.status == GitChangeStatus.renamed || file.status == GitChangeStatus.copied)
			{
				file.old_path = git.token('\0', budget);
				requireFormat(!file.old_path.empty, "empty old path in git listing");
			}
			file.path = git.token('\0', budget);
			requireFormat(!file.path.empty && file.path != file.old_path, "invalid path in git listing");
			return file;
		});
	foreach (ref file; files)
	{
		git.record(() {
			import std.array : join;
			auto fields = git.token('\0', budget).split('	');
			requireFormat(fields.length >= 3, "malformed git numstat");
			auto path = fields[2 .. $].join("\t");
			if (file.old_path is null)
				requireFormat(path == file.path, "raw diff-tree and numstat paths disagree");
			else
			{
				requireFormat(path.empty, "malformed paired git numstat");
				requireFormat(git.token('\0', budget) == file.old_path
					&& git.token('\0', budget) == file.path, "raw diff-tree and numstat paths disagree");
			}
			file.binary = fields[0] == "-" && fields[1] == "-";
			if (!file.binary)
			{
				file.added = parseGitNumber!uint(fields[0]);
				file.deleted = parseGitNumber!uint(fields[1]);
			}
		});
		auto path = sanitize(file.path);
		auto oldPath = sanitize(file.old_path);
		// Known limit: sanitized names can be displayed but cannot identify patch rows.
		file.path_lossy = path != file.path || oldPath != file.old_path;
		file.path = path;
		file.old_path = oldPath;
	}
	return files;
}

version (unittest) private GitChangedFile[] parseDiffTreeListing(string bytes)
{
	auto git = new GitProcess(bytes);
	auto files = exchange(git, () => parseDiffTreeListing(git, showMaxBytes));
	git.finish();
	return files;
}

private enum newlineMarker = "\\ No newline at end of file";

private GitDiffHunk parseHunk(GitProcess git, string line, ref size_t budget, ref bool marked)
{
	import std.regex : ctRegex, matchAll;
	auto header = sanitize(line).matchAll(ctRegex!(r"^@@ -([0-9]+)(?:,([0-9]+))? \+([0-9]+)(?:,([0-9]+))? @@(?: .*)?$")).front;
	requireFormat(!header.empty, "malformed git hunk header");
	GitDiffHunk hunk;
	hunk.old_start = parseGitNumber!uint(header[1]);
	hunk.old_lines = header[2].length ? parseGitNumber!uint(header[2]) : 1;
	hunk.new_start = parseGitNumber!uint(header[3]);
	hunk.new_lines = header[4].length ? parseGitNumber!uint(header[4]) : 1;
	requireFormat(header[2] != "1" && header[4] != "1" && (hunk.old_lines || hunk.new_lines)
		&& (hunk.old_start || !hunk.old_lines) && (hunk.new_start || !hunk.new_lines),
		"invalid git hunk ranges");
	auto oldRemaining = hunk.old_lines;
	auto newRemaining = hunk.new_lines;
	bool oldMarked, newMarked;
	while (oldRemaining || newRemaining)
	{
		line = git.line(budget);
		requireFormat(!line.empty, "empty line in git hunk");
		auto oldSide = line[0] == ' ' || line[0] == '-';
		auto newSide = line[0] == ' ' || line[0] == '+';
		requireFormat(oldSide || newSide, "unexpected git hunk line");
		requireFormat((!oldSide || oldRemaining) && (!newSide || newRemaining), "git hunk line counts disagree");
		oldRemaining -= oldSide;
		newRemaining -= newSide;
		hunk.lines ~= sanitize(line);
		if (git.starts(newlineMarker))
		{
			requireFormat(git.line(budget) == newlineMarker
				&& (!oldSide || (!oldRemaining && !oldMarked))
				&& (!newSide || (!newRemaining && !newMarked)), "invalid git no-newline marker");
			oldMarked |= oldSide;
			newMarked |= newSide;
			marked = true;
		}
	}
	return hunk;
}

private struct FilePair
{
	string oldMode;
	string newMode;
	string oldOid;
	string newOid;
}

private FilePair[] expectedSections(GitCommitFileQuery query)
{
	auto pair = FilePair(query.oldMode, query.newMode, query.oldOid, query.newOid);
	if (query.oldMode != "000000" && query.newMode != "000000" && typeChanged(query.oldMode, query.newMode))
		return [FilePair(query.oldMode, "000000", query.oldOid, zeroOid),
			FilePair("000000", query.newMode, zeroOid, query.newOid)];
	return [pair];
}

private enum sectionHeader = "diff --git ";

private string gitQuote(string path)
{
	import std.algorithm : any;
	import std.array : appender;
	bool quotedByte(ubyte c) { return c < 0x20 || c >= 0x7F || c == '"' || c == '\\'; }
	if (!path.representation.any!quotedByte)
		return path;
	auto result = appender!string;
	result.put('"');
	foreach (byteValue; path.representation)
	{
		switch (byteValue)
		{
			case 7: result.put("\\a"); break;
			case 8: result.put("\\b"); break;
			case 9: result.put("\\t"); break;
			case 10: result.put("\\n"); break;
			case 11: result.put("\\v"); break;
			case 12: result.put("\\f"); break;
			case 13: result.put("\\r"); break;
			case '"', '\\':
				result.put('\\');
				result.put(cast(char) byteValue);
				break;
			default:
				if (quotedByte(byteValue))
				{
					result.put('\\');
					result.put(cast(char) ('0' + (byteValue >> 6)));
					result.put(cast(char) ('0' + ((byteValue >> 3) & 7)));
					result.put(cast(char) ('0' + (byteValue & 7)));
				}
				else
					result.put(cast(char) byteValue);
		}
	}
	result.put('"');
	return result.data;
}

private string pathTab(string path)
{
	return path.canFind(' ') ? "\t" : "";
}

private string[] expectedHeader(FilePair pair, string oldPath, string path)
{
	auto lines = [sectionHeader ~ gitQuote("a/" ~ oldPath) ~ " " ~ gitQuote("b/" ~ path)];
	if (pair.oldMode == "000000")
		lines ~= "new file mode " ~ pair.newMode;
	else if (pair.newMode == "000000")
		lines ~= "deleted file mode " ~ pair.oldMode;
	else if (pair.oldMode != pair.newMode)
		lines ~= ["old mode " ~ pair.oldMode, "new mode " ~ pair.newMode];
	if (pair.oldOid != pair.newOid)
		lines ~= "index " ~ pair.oldOid ~ ".." ~ pair.newOid ~ (pair.oldMode == pair.newMode ? " " ~ pair.oldMode : "");
	return lines;
}

private void readSection(GitProcess git, ref size_t budget, FilePair pair, string path, string oldPath,
	ref GitDiffHunk[] hunks, ref bool binary)
{
	auto mismatch = "the commit's change for " ~ path ~ " does not match the request";
	foreach (expected; expectedHeader(pair, oldPath, path))
		requireFormat(git.line(budget) == expected, mismatch);
	if (git.done() || git.starts(sectionHeader))
		return;

	auto oldName = pair.oldMode == "000000" ? "/dev/null" : gitQuote("a/" ~ oldPath);
	auto newName = pair.newMode == "000000" ? "/dev/null" : gitQuote("b/" ~ path);
	auto line = git.line(budget);
	if (line.startsWith("Binary files "))
	{
		requireFormat(line == "Binary files " ~ oldName ~ " and " ~ newName ~ " differ", mismatch);
		binary = true;
		return;
	}

	requireFormat(line == "--- " ~ oldName ~ (pair.oldMode == "000000" ? "" : pathTab(oldPath))
		&& git.line(budget) == "+++ " ~ newName ~ (pair.newMode == "000000" ? "" : pathTab(path)), mismatch);
	bool marked;
	GitDiffHunk* previous;
	do
	{
		requireFormat(!marked, "git hunk following a no-newline marker");
		auto hunk = parseHunk(git, git.line(budget), budget, marked);
		if (previous !is null)
			requireFormat(hunk.old_start > cast(ulong) previous.old_start + previous.old_lines - (previous.old_lines != 0)
				&& hunk.new_start > cast(ulong) previous.new_start + previous.new_lines - (previous.new_lines != 0), "overlapping git hunks");
		hunks ~= hunk;
		previous = &hunks[$ - 1];
	}
	while (!git.done() && !git.starts(sectionHeader));
}

GitCommitView readGitCommitView(string gitPath, string hash, string[] repositories, size_t listCap = showMaxBytes)
{
	validateGitReference(hash, repositories);
	checkGitVersion(gitPath);
	auto walk = ReferenceWalk(repositories);
	GitCommitView view;
	auto reference = walk.resolve((repository) => attemptCard(gitPath, repository, hash, listCap, view));
	enforce(reference.resolution.kind == ResolutionKind.commit, reference.resolution.reason);
	return view;
}

private Resolution attemptCard(string gitPath, string repository, string hash, size_t listCap, ref GitCommitView view)
{
	import std.algorithm : min;
	import std.array : array;
	import std.algorithm : map;

	auto objects = new RepositoryObjects(gitPath, repository);
	scope (exit) objects.close();
	auto resolution = objects.resolve([hash])[hash];
	if (resolution.kind != ResolutionKind.commit)
	{
		objects.finish();
		return resolution;
	}
	auto oid = resolution.oid;
	auto commit = readCardMetadata(gitPath, repository, oid, objects.mailmap);
	auto candidates = messageHashCandidates(commit.subject ~ "\n" ~ commit.body);
	auto resolved = objects.resolve(candidates.map!toLower.array);
	GitMessageReference[] references;
	foreach (text; candidates)
	{
		auto match = resolved[text.toLower];
		if (match.kind == ResolutionKind.commit)
			references ~= GitMessageReference(text, match.oid);
	}
	GitChangedFile[] files;
	try
		files = collect(gitAt(gitPath, repository) ~ ["show", "-z", "--no-abbrev", "--raw", "--numstat"]
			~ diffFormat ~ showFormat ~ [oid, "--"], "git could not list commit changes",
			(GitProcess git) => parseDiffTreeListing(git, listCap));
	catch (GitOutputLimit)
		throw new GitOutputLimit("the commit changes too much to list");
	objects.finish();
	ulong added, deleted;
	foreach (ref const file; files)
	{
		added += file.added;
		deleted += file.deleted;
	}
	view = GitCommitView(repository, oid, commit.parents, commit.author, commit.committer,
		commit.subject, commit.body, references, files[0 .. min(files.length, maxChangedFiles)], files.length,
		added, deleted);
	return resolution;
}

private struct TreeEntry
{
	string mode;
	string oid;
}

private TreeEntry parseTreeEntry(GitProcess git, string path)
{
	if (git.done())
		return TreeEntry();
	size_t budget = showMaxBytes;
	auto record = git.token('\0', budget);
	auto tab = record.representation.countUntil(cast(ubyte) '\t');
	requireFormat(tab >= 0, "malformed git tree record");
	auto fields = record[0 .. tab].split(' ');
	requireFormat(fields.length == 3 && isOid(fields[2]) && fields[2] != zeroOid, "malformed git tree record");
	string kind;
	switch (fields[0])
	{
		case "040000": kind = "tree"; break;
		case "160000": kind = "commit"; break;
		case "100644", "100755", "120000": kind = "blob"; break;
		default: throw new GitMalformed("unexpected git tree mode " ~ fields[0]);
	}
	requireFormat(fields[1] == kind && record[tab + 1 .. $] == path, "malformed git tree entry");
	requireFormat(git.done(), "duplicate exact git tree entry for " ~ path);
	return TreeEntry(fields[0], fields[2]);
}

private TreeEntry readTreeEntry(string[] git, string revision, string path, Duration timeout)
{
	return collect(git ~ ["ls-tree", "-z", "--full-tree", revision, "--", ":(top,literal)" ~ path],
		"git could not read tree entry for " ~ path, (GitProcess process) => parseTreeEntry(process, path),
		timeout: timeout);
}

private bool matchesTreeEntry(TreeEntry entry, string mode, string oid)
{
	return entry.mode.empty || entry.mode == "040000" ? mode == "000000" : entry.mode == mode && entry.oid == oid;
}

private GitFileTexts readGitFileTexts(string[] git, GitCommitFileQuery query, Duration timeout)
{
	string input;
	foreach (oid; [query.oldOid, query.newOid])
		if (oid != zeroOid)
			input ~= oid ~ "\n";

	return collect(git ~ ["cat-file", "--batch"], "git could not read file blobs", (GitProcess process) {
		string readBlob(string oid)
		{
			if (oid == zeroOid)
				return "";
			size_t headerBudget = 128;
			auto reply = parseObjectReply(oid, process.line(headerBudget));
			requireFormat(reply.type == "blob", "expected git blob");
			if (reply.size > maxTextBytes)
				throw new GitOutputLimit();
			return sanitize(process.batchBody(reply.size));
		}

		// The texts are raw blobs, even when the patch uses textconv.
		auto oldText = readBlob(query.oldOid);
		return GitFileTexts(oldText, readBlob(query.newOid));
	}, input, timeout);
}

GitFileDiff readGitFileDiff(string gitPath, GitCommitFileQuery query,
	size_t diffCap = maxDiffBytes, Duration timeout = gitDeadline)
{
	validateGitCommitFile(query);
	checkGitVersion(gitPath);
	auto objects = new RepositoryObjects(gitPath, query.repository, timeout);
	scope (exit) objects.close();
	auto result = objects.resolve([query.commit])[query.commit];
	objects.finish();
	enforce(result.kind == ResolutionKind.commit && result.oid == query.commit, result.reason);
	auto git = gitAt(gitPath, query.repository);
	string[] parents;
	readCommitLog(gitPath, query.repository, [query.commit], "%H%x00%P", 1,
		timeout, (fields) { parents = parseParents(fields[0]); });
	// Known limit: a replace ref on the empty tree can make root or shallow-boundary rows fail validation.
	auto parent = parents.empty ? emptyTree : parents[0];
	auto oldPath = query.oldPath is null ? query.path : query.oldPath;
	auto missing = "the commit has no change for " ~ query.path;
	enforce(query.oldPath is null || (oldPath != query.path && !typeChanged(query.oldMode, query.newMode)), missing);
	enforce(matchesTreeEntry(readTreeEntry(git, parent, oldPath, timeout), query.oldMode, query.oldOid)
		&& matchesTreeEntry(readTreeEntry(git, query.commit, query.path, timeout), query.newMode, query.newOid), missing);
	// Known limit: a crafted but real pair may be absent from the listing. Proving Git's
	// pairing requires repository-wide rename detection, and the task's
	// sandbox already has access to the verified entries.
	if (query.oldOid == query.newOid && query.oldMode == query.newMode)
	{
		enforce(query.oldPath !is null, missing);
		// Known limit: whole-commit git show can emit a hunk for an R100 pair whose paths
		// use different textconv drivers. The isolated git diff of identical
		// blobs emits nothing, so this view reports no content change.
		return GitFileDiff(GitFileDiffKind.no_content_change);
	}

	// Known limit: an isolated patch can classify content as binary at a low
	// core.bigFileThreshold even when the whole-commit show renders it as text.
	// Numstat ignores textconv and can list a binary row whose patch is converted text.
	auto command = git;
	if (query.oldPath is null)
		command ~= ["show"] ~ diffFormat ~ showFormat ~ patchFormat ~ ["--no-renames", query.commit,
			"--", ":(top,literal)" ~ query.path];
	else
	{
		enforce(query.oldMode != "160000" && query.newMode != "160000",
			"git pairs gitlinks only when they are identical");
		command ~= ["diff"] ~ diffFormat ~ patchFormat
			~ [parent ~ ":" ~ oldPath, query.commit ~ ":" ~ query.path, "--"];
	}

	auto process = new GitProcess(command, "git could not read file patch", timeout);
	scope (exit) process.close();
	process.closeInput();
	GitFileDiff diff;
	try
		diff = exchange(process, () => parseFilePatch(process, query, oldPath, diffCap));
	catch (GitOutputLimit)
		return GitFileDiff(GitFileDiffKind.too_large);

	if (diff.kind == GitFileDiffKind.text && query.oldMode != "160000" && query.newMode != "160000")
	{
		try
			diff.texts = Nullable!GitFileTexts(readGitFileTexts(git, query, timeout));
		catch (GitOutputLimit)
		{
			// Keep the line diff when either side exceeds the text budget.
		}
	}
	return diff;
}

private GitFileDiff parseFilePatch(GitProcess process, GitCommitFileQuery query, string oldPath, size_t budget)
{
	GitDiffHunk[] hunks;
	bool binary;
	if (!process.done())
		foreach (pair; expectedSections(query))
			readSection(process, budget, pair, query.path, oldPath, hunks, binary);
	// Known limit: a literal pathspec can also include descendants. The requested row
	// is complete here, so neither subsequent output nor its exit status is used.
	if (query.oldPath is null && process.starts(sectionHeader))
		process.abandon();
	else
		process.finish();
	if (binary)
		return GitFileDiff(GitFileDiffKind.binary);
	return GitFileDiff(hunks.length ? GitFileDiffKind.text : GitFileDiffKind.no_content_change, hunks);
}

struct GitCommitQuery
{
	string hash;
	string[] repositories;
}

struct GitCommitFileQuery
{
	string repository;
	string commit;
	string path;
	string oldMode;
	string newMode;
	string oldOid;
	string newOid;
	string oldPath;
}

alias GitSandboxRunner = Promise!SandboxedCommandResult delegate(int, string[]);

private T parseGitOutput(T)(SandboxedCommandResult result)
{
	enforce(result.status == 0, result.stderr.strip);
	// Known limit: ae jsonParse gives absent fields their default values.
	return jsonParse!T(cast(string) result.stdout);
}

private immutable(ubyte)[] checkedGitOutput(T)(SandboxedCommandResult result)
{
	return cast(immutable(ubyte)[]) toJson(parseGitOutput!T(result));
}

Promise!(immutable(ubyte)[]) readGitCommit(GitSandboxRunner run, int tid, GitCommitQuery query)
{
	validateGitReference(query.hash, query.repositories);
	return run(tid, [cydoBinaryPath, "read-git-commit", "--", query.hash] ~ query.repositories)
		.then((SandboxedCommandResult result) => checkedGitOutput!GitCommitView(result));
}

Promise!(immutable(ubyte)[]) readGitCommitFile(GitSandboxRunner run, int tid, GitCommitFileQuery query)
{
	validateGitCommitFile(query);
	auto args = [cydoBinaryPath, "read-git-diff", "--", query.repository, query.commit, query.path,
		query.oldMode, query.newMode, query.oldOid, query.newOid];
	if (query.oldPath !is null)
		args ~= query.oldPath;
	return run(tid, args).then((SandboxedCommandResult result) => checkedGitOutput!GitFileDiff(result));
}

struct GitSubjectsCommandReference
{
	string hash;
	uint[] repositories;
}

struct GitSubjectsCommand
{
	string[] repositories;
	GitSubjectsCommandReference[] references;
}

GitSubjectsCommand buildSubjectsCommand(GitCommitSubjectsRequest request)
{
	enforce(request.references.length >= 1 && request.references.length <= maxBatchReferences,
		"expected 1–64 git references");
	GitSubjectsCommand command;
	uint[string] indices;
	foreach (reference; request.references)
	{
		validateGitReference(reference.hash, reference.repositories);
		GitSubjectsCommandReference mapped;
		mapped.hash = reference.hash;
		foreach (repository; reference.repositories)
		{
			auto index = repository in indices;
			if (index is null)
			{
				enforce(command.repositories.length < maxBatchRepositories,
					"expected at most 16 distinct repositories");
				indices[repository] = cast(uint) command.repositories.length;
				command.repositories ~= repository;
				index = repository in indices;
			}
			mapped.repositories ~= *index;
		}
		command.references ~= mapped;
	}
	return command;
}

private string[] referencedRepositories(const ref GitSubjectsCommand command,
	const ref GitSubjectsCommandReference reference)
{
	string[] repositories;
	foreach (index; reference.repositories)
	{
		enforce(index < command.repositories.length, "invalid git subjects repository index");
		repositories ~= command.repositories[index];
	}
	return repositories;
}

void validateGitSubjectsCommand(GitSubjectsCommand command)
{
	enforce(command.references.length >= 1 && command.references.length <= maxBatchReferences,
		"expected 1–64 git references");
	enforce(command.repositories.length <= maxBatchRepositories, "expected at most 16 repositories");
	foreach (repo; command.repositories)
		validateRepository(repo);
	foreach (ref reference; command.references)
		validateGitReference(reference.hash, referencedRepositories(command, reference));
}

GitCommitSubjects readGitSubjects(string gitPath, GitSubjectsCommand command, Duration timeout = gitDeadline)
{
	validateGitSubjectsCommand(command);
	checkGitVersion(gitPath);
	struct RepositoryTable
	{
		Resolution[string] resolutions;
		GitRepositoryFailure failure;
	}
	RepositoryTable[string] tables;
	GitCommitSubjects subjects;
	subjects.results.length = command.references.length;
	ReferenceWalk[] walks;
	bool[] finalResults = new bool[command.references.length];
	size_t[] pending;
	foreach (i, ref reference; command.references)
	{
		walks ~= ReferenceWalk(referencedRepositories(command, reference));
		pending ~= i;
	}

	Resolution lookup(string repository, string hash)
	{
		import std.algorithm : any;
		auto table = repository in tables;
		if (table is null)
		{
			string[] names;
			foreach (i, ref reference; command.references)
				if (!finalResults[i] && reference.repositories.any!(index => command.repositories[index] == repository))
					names ~= reference.hash;

			RepositoryTable loaded;
			try
			{
				auto objects = new RepositoryObjects(gitPath, repository, timeout);
				scope (exit) objects.close();
				loaded.resolutions = objects.resolve(names);
				objects.finish();
			}
			catch (GitRepositoryFailure failure)
				loaded.failure = failure;
			tables[repository] = loaded;
			table = repository in tables;
		}
		if (table.failure !is null)
			throw table.failure;
		return table.resolutions[hash];
	}

	alias Status = GitReferenceStatus;
	while (pending.length)
	{
		struct Group
		{
			string repository;
			string[] oids;
			size_t[] indices;
			string[] requestedOids;
		}
		Group[] groups;
		size_t[string] groupIndices;
		foreach (i; pending)
		{
			auto resolved = walks[i].resolve((repository) => lookup(repository, command.references[i].hash));
			auto result = resolved.resolution;
			final switch (result.kind)
			{
				case ResolutionKind.commit:
					if (resolved.repository !in groupIndices)
					{
						groupIndices[resolved.repository] = groups.length;
						groups ~= Group(resolved.repository);
					}
					auto group = &groups[groupIndices[resolved.repository]];
					if (!group.oids.canFind(result.oid))
						group.oids ~= result.oid;
					group.indices ~= i;
					group.requestedOids ~= result.oid;
					break;
				case ResolutionKind.missing:
					finalResults[i] = true;
					subjects.results[i] = GitCommitSubject(Status.not_found, reason: result.reason);
					break;
				case ResolutionKind.ambiguous:
					finalResults[i] = true;
					subjects.results[i] = GitCommitSubject(Status.ambiguous, reason: result.reason);
					break;
				case ResolutionKind.notACommit:
					finalResults[i] = true;
					subjects.results[i] = GitCommitSubject(Status.not_a_commit, reason: result.reason);
					break;
				case ResolutionKind.tooLarge:
					finalResults[i] = true;
					subjects.results[i] = GitCommitSubject(Status.too_large, reason: result.reason);
					break;
				case ResolutionKind.unsupportedObjectFormat:
					assert(0, "the walk must aggregate per-repository failures");
			}
		}

		pending = null;
		foreach (ref group; groups)
		{
			auto formatted = readSubjectsByOid(gitPath, group.repository, group.oids, timeout);
			foreach (position, i; group.indices)
			{
				auto oid = group.requestedOids[position];
				auto result = formatted[oid];
				if (result.repositoryReason.length)
				{
					walks[i].reject(group.repository, result.repositoryReason);
					pending ~= i;
				}
				else
				{
					finalResults[i] = true;
					subjects.results[i] = GitCommitSubject(Status.resolved, group.repository, oid, result.subject);
				}
			}
		}
	}
	return subjects;
}

private struct SubjectRead
{
	string subject;
	string repositoryReason;
}

private SubjectRead[string] readSubjectsByOid(string gitPath, string repository, string[] oids, Duration timeout)
{
	enum subjectFields = "%H%x00%s";
	SubjectRead[string] results;
	try
	{
		auto records = readCommitLog(gitPath, repository, oids, subjectFields, 1, timeout);
		foreach (i, oid; oids)
			results[oid] = SubjectRead(wireText(records[i]));
	}
	catch (GitRepositoryFailure e)
	{
		// A rejected multi-object formatter can still read some of the
		// commits individually. Keep the outcome scoped to each object.
		if (oids.length > 1)
			foreach (oid; oids)
			{
				try
					results[oid] = SubjectRead(wireText(readCommitLog(gitPath, repository, [oid], subjectFields, 1, timeout)[0]));
				catch (GitRepositoryFailure singleFailure)
					results[oid] = SubjectRead(repositoryReason: singleFailure.msg);
			}
		else
			foreach (oid; oids)
				results[oid] = SubjectRead(repositoryReason: e.msg);
	}
	return results;
}

Promise!(immutable(ubyte)[]) readGitCommitSubjects(GitSandboxRunner run, int tid, GitCommitSubjectsRequest request)
{
	auto command = buildSubjectsCommand(request);
	return run(tid, [cydoBinaryPath, "read-git-subjects", "--", toJson(command.references)] ~ command.repositories)
		.then((SandboxedCommandResult result) {
			auto subjects = parseGitOutput!GitCommitSubjects(result);
			enforce(subjects.results.length == request.references.length,
				"git subject results do not match the reference count");
			return cast(immutable(ubyte)[]) toJson(subjects);
		});
}

unittest
{
	assert(hardenedGitEnvironment()["GIT_ALLOW_PROTOCOL"] == "");
}

version (unittest) private size_t[] recordEnds(string bytes, char separator, size_t[] tokenCounts)
{
	size_t[] ends = [0];
	size_t offset;
	foreach (count; tokenCounts)
	{
		foreach (i; 0 .. count)
		{
			auto length = bytes[offset .. $].representation.countUntil(cast(ubyte) separator);
			assert(length >= 0);
			offset += length + 1;
		}
		ends ~= offset;
	}
	assert(offset == bytes.length);
	return ends;
}

version (unittest) private void sweepGitOutput(string name, string bytes, size_t[] boundaries,
	size_t[] successfulEnds, void delegate(GitProcess) parse)
{
	import std.exception : collectException;
	import std.format : format;
	foreach (cut; 0 .. bytes.length + 1)
		foreach (status; [0, 128])
		{
			auto process = new GitProcess(bytes[0 .. cut], status);
			auto failure = collectException({
				exchange(process, () => parse(process));
				process.finish();
			}());
			auto context = format("%s at byte %s, status %s: %s", name, cut, status,
				failure ? failure.msg : "success");
			if (status == 128 && boundaries.canFind(cut))
				assert(cast(GitRepositoryFailure) failure, context);
			else if (status == 0 && successfulEnds.canFind(cut))
				assert(failure is null, context);
			else
				assert(cast(GitMalformed) failure, context);
		}
}

unittest // Every prefix of real Git output classifies by the declared record boundary.
{
	import std.algorithm : count;
	import std.array : replicate;
	import std.file : remove, symlink;
	import std.path : buildPath;
	import std.string : lastIndexOf;
	auto fixture = GitViewTestRepo("sha1");
	fixture.put("edit", "before\n");
	fixture.put("type", "regular\n");
	fixture.put("bin", "before\0");
	auto base = fixture.commit("Parent");
	fixture.put("edit", "after\n");
	fixture.put("add", "added\n");
	fixture.put("bin", "after\0");
	auto typePath = buildPath(fixture.repo, "type");
	remove(typePath);
	symlink("target", typePath);
	auto tip = fixture.commit("Child");
	auto catOutput = fixture.git("cat-file", "--batch-check=%(objectname) %(objecttype) %(objectsize)",
		"--batch-all-objects");
	// A direct query's reply is one of the exact lines emitted by batch-check.
	string reply;
	foreach (line; catOutput.split('\n'))
		if (line.startsWith(tip))
			reply = line ~ "\n";
	assert(!reply.empty);
	sweepGitOutput("cat-file", reply, [0, reply.length], [reply.length], (git) {
		size_t budget = 128;
		assert(parseObjectReply(tip, git.line(budget)).type == "commit");
	});

	auto prefix = tip[0 .. 12];
	auto names = fixture.git("rev-parse", "--disambiguate=" ~ prefix) ~ "\n";
	sweepGitOutput("disambiguate", names, [0, names.length], [0, names.length], (git) {
		auto values = parseCandidates(git, [prefix]);
		assert(values.empty || values[prefix] == [tip]);
	});
	auto log = fixture.git("log", "-z", "--no-walk=unsorted", "--format=tformat:%H%x00%s", tip, base);
	sweepGitOutput("log", log, recordEnds(log, '\0', [2, 2]), [log.length], (git) {
		assert(parseCommitLog(git, [tip, base], 1, null) == ["Child", "Parent"]);
	});
	auto rows = fixture.git("show", "-z", "--raw", "--numstat", "--format=", "--no-abbrev", tip);
	sweepGitOutput("listing", rows, recordEnds(rows, '\0', [2, 2, 2, 2, 1, 1, 1, 1]),
		[0, rows.length], (git) {
			auto files = parseDiffTreeListing(git, showMaxBytes);
			assert(files.empty || files.length == 4);
		});
	auto entry = fixture.git("ls-tree", "-z", "--full-tree", tip, "--", "edit");
	sweepGitOutput("ls-tree", entry, [0, entry.length], [0, entry.length], (git) {
		auto result = parseTreeEntry(git, "edit");
		assert(result.mode.empty || result.mode == "100644");
	});

	foreach (path; ["edit", "add", "type", "bin"])
	{
		auto query = fixture.fileQuery(tip, path);
		auto patch = fixture.git("show", "--format=", "--full-index", "--no-renames", "-p", tip, "--", path) ~ "\n";
		size_t[] successes = [0, patch.length];
		// A complete header can stand on its own. The last hunk can also
		// end before an optional no-newline marker.
		auto headerEnd = patch.lastIndexOf(path == "bin" ? "\nBinary files " : "\n--- ");
		assert(headerEnd >= 0);
		successes ~= headerEnd + 1;
		if (path == "type")
		{
			auto marker = patch.lastIndexOf("\n\\ No newline at end of file");
			assert(marker >= 0);
			successes ~= marker + 1;
		}
		auto boundaries = recordEnds(patch, '\n', [cast(size_t) 1].replicate(cast(size_t) patch.count('\n')));
		sweepGitOutput(path, patch, boundaries, successes, (git) {
			auto result = parseFilePatch(git, query, path, maxDiffBytes);
			assert(result.kind == GitFileDiffKind.no_content_change
				|| result.kind == (path == "bin" ? GitFileDiffKind.binary : GitFileDiffKind.text));
		});
	}
}

unittest // Patch mutations validate exact Git headers and hunk structure independently.
{
	import std.array : replace;
	import std.exception : assertThrown;
	enum a = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
	enum b = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
	enum path = "q y\tz";
	enum start = "diff --git \"a/q y\\tz\" \"b/q y\\tz\"\n";
	enum index = "index " ~ a ~ ".." ~ b ~ " 100644\n";
	enum oldHeader = "--- \"a/q y\\tz\"\t\n";
	enum newHeader = "+++ \"b/q y\\tz\"\t\n";
	enum range = "@@ -1 +1 @@\n";
	enum marker = "\\ No newline at end of file\n";
	enum patch = start ~ index ~ oldHeader ~ newHeader ~ range ~ "-old\n" ~ marker ~ "+new\n";
	auto query = GitCommitFileQuery("/repo", a, path, "100644", "100644", a, b);
	GitFileDiff parse(string bytes)
	{
		auto git = new GitProcess(bytes);
		return exchange(git, () => parseFilePatch(git, query, path, maxDiffBytes));
	}
	assert(parse(patch).hunks == [GitDiffHunk(1, 1, 1, 1, ["-old", "+new"])]);
	foreach (mutation; [
		[start, "diff --git a/q y\\tz b/q y\\tz\n"],
		[index, "index " ~ b ~ ".." ~ b ~ " 100644\n"],
		[index, "index " ~ a[0 .. $ - 1] ~ ".." ~ b ~ " 100644\n"],
		[index, "index " ~ a ~ ".." ~ b ~ " 100600\n"],
		[index, index ~ "similarity index 90%\n"],
		[index, index ~ "rename from x\n"],
		[index, index ~ "unknown header\n"],
		[oldHeader, "--- /dev/null\n"],
		[oldHeader, "--- \"a/q y\\tz\"\n"],
		[newHeader, "+++ \n"],
		[newHeader, "+++ \"b/q x\\tz\"\t\n"],
		[newHeader, "+++ \"b/q y\\tz\"\t\t\n"],
		[range, "@@ -01 +1 @@\n"],
		[range, "@@ -1,1 +1 @@\n"],
		[range, "@@ -1 +1,2 @@\n"],
		[range, "garbage\n" ~ range],
		["-old\n", "xold\n"],
		["-old\n", "\n"],
		[marker, marker ~ marker],
		[marker, "\\ No newline at end of filE\n"],
	])
		assertThrown!GitMalformed(parse(patch.replace(mutation[0], mutation[1])));
	// Start offsets remain valid when the declared line counts still agree.
	assert(parse(patch.replace(range, "@@ -2 +1 @@\n")).hunks[0].old_start == 2);
	enum binary = start ~ index ~ "Binary files \"a/q y\\tz\" and \"b/q y\\tz\" differ\n";
	assert(parse(binary).kind == GitFileDiffKind.binary);
	assertThrown!GitMalformed(parse(binary.replace(" and \"", " and x\"")));
}

unittest // Record field mutations preserve or reject exactly the changed value.
{
	import std.array : replace;
	import std.exception : assertThrown;
	enum a = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
	enum b = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
	auto parsed = parseObjectReply(a, a ~ " commit 27");
	assert(parsed == ObjectReply(a, "commit", 27));
	assert(parseObjectReply(a, a ~ " commit 28").size == 28);
	assert(parseObjectReply(a, a ~ " tree 27").type == "tree");
	foreach (mutant; [b ~ " commit 27", a[1 .. $] ~ " commit 27", "A" ~ a[1 .. $] ~ " commit 27",
		zeroOid ~ " commit 27", a ~ " bogus 27", a ~ " commit +27", a ~ " commit 027", a ~ " ambiguous"])
		assertThrown!GitMalformed(parseObjectReply(a, mutant));
	assert(parseObjectReply(a ~ "^{tree}", b ~ " tree 27").oid == b);
	assertThrown!GitMalformed(parseObjectReply(a ~ "^{tree}", b ~ " blob 27"));

	enum raw = ":100644 100644 " ~ a ~ " " ~ b ~ " M\0file\0";
	enum stat = "1\t2\tfile\0";
	assert(parseDiffTreeListing(raw ~ stat)[0].path == "file");
	assert(parseDiffTreeListing(raw.replace(b, a) ~ stat)[0].new_oid == a);
	assert(parseDiffTreeListing(raw ~ stat.replace("1\t", "3\t"))[0].added == 3);
	foreach (mode; ["100600", "10064", ""])
		assertThrown!GitMalformed(parseDiffTreeListing(raw.replace(":100644 ", ":" ~ mode ~ " ") ~ stat));
	foreach (mutant; ["01\t2\tfile\0", "-\t2\tfile\0", "1\t2\tother\0", "1\t2\t\0"])
		assertThrown!GitMalformed(parseDiffTreeListing(raw ~ mutant));
	assertThrown!GitMalformed(parseDiffTreeListing(raw.replace(" M\0", " R100\0file\0") ~ stat));

	enum treeRecord = "100644 blob " ~ a ~ "\tfile\0";
	assert(parseTreeEntry(new GitProcess(treeRecord), "file") == TreeEntry("100644", a));
	assert(parseTreeEntry(new GitProcess(treeRecord.replace(a, b)), "file").oid == b);
	foreach (mutation; [["100644", "10064"], ["blob", "tree"], [a, zeroOid], ["file", "other"], ["file", ""]])
		assertThrown!GitMalformed(parseTreeEntry(new GitProcess(treeRecord.replace(mutation[0], mutation[1])), "file"));

	auto match = parseCandidates(new GitProcess(a ~ "\n"), [a[0 .. 4]])[a[0 .. 4]];
	assert(match == [a]);
	assertThrown!GitMalformed(parseCandidates(new GitProcess(b ~ "\n"), [a[0 .. 4]]));
	assertThrown!GitMalformed(parseCandidates(new GitProcess(a[1 .. $] ~ "\n"), [a[0 .. 4]]));

	enum date = "2025-01-02T03:04:05+00:00";
	enum log = a ~ "\0" ~ b ~ "\0author\0email\0" ~ date ~ "\0";
	void validate(string[] fields)
	{
		parseParents(fields[0]);
		logPerson(fields[1 .. $]);
	}
	assert(parseCommitLog(new GitProcess(log), [a], 4, &validate) == [b, "author", "email", date]);
	assert(parseCommitLog(new GitProcess(log.replace("author", "other")), [a], 4, &validate)[1] == "other");
	foreach (mutation; [[a, b], [b, zeroOid], [date, "2025-01-02"], [date, ""]])
		assertThrown!GitMalformed(parseCommitLog(new GitProcess(log.replace(mutation[0], mutation[1])), [a], 4, &validate));
}

unittest // Raw diff statuses and similarity scores.
{
	import std.exception : assertThrown;

	foreach (token, status; ["A": GitChangeStatus.added, "C100": GitChangeStatus.copied,
		"D": GitChangeStatus.deleted, "M": GitChangeStatus.modified,
		"R097": GitChangeStatus.renamed, "T": GitChangeStatus.type_changed])
		assert(parseGitChangeStatus(token) == status, token);
	foreach (token; ["", "U", "X", "M050", "R", "R09", "R101", "C1000"])
		assertThrown(parseGitChangeStatus(token));
}

unittest // A failed Git command allows card fallback only at a record boundary.
{
	import core.sys.posix.sys.stat : chmod;
	import std.conv : octal;
	import std.exception : collectException;
	import std.file : write;
	import std.path : buildPath;

	auto first = GitViewTestRepo("sha1");
	auto second = GitViewTestRepo("sha1");
	first.put("file", "same\n");
	second.put("file", "same\n");
	auto oid = first.commit("Same");
	assert(second.commit("Same") == oid);
	auto query = GitCommitQuery(oid, [first.repo, second.repo]);
	auto wrapper = buildPath(first.root, "git");

	foreach (command, partial; ["cat-file": "header", "log": oid ~ "\\000", "show": ":100644"])
	{
		foreach (output; ["", partial])
		{
			write(wrapper, "#!/bin/sh\nrepo=\nprevious=\nfor arg do\n"
				~ "  if [ \"$previous\" = -C ]; then repo=$arg; fi\n"
				~ "  if [ \"$arg\" = '" ~ command ~ "' ] && [ \"$repo\" = '" ~ first.repo ~ "' ]; then\n"
				~ (command == "cat-file" ? "    IFS= read -r oid\n"
					: command == "log" ? "    while IFS= read -r oid; do :; done\n" : "")
				~ "    printf '" ~ output ~ "'\n    exit 128\n  fi\n"
				~ "  previous=$arg\ndone\nexec '" ~ first.gitPath ~ "' \"$@\"\n");
			assert(chmod((wrapper ~ "\0").ptr, octal!755) == 0);
			if (output.empty)
				assert(readGitCommitView(wrapper, query.hash, query.repositories).repository == second.repo);
			else
			{
				auto failure = collectException(readGitCommitView(wrapper, query.hash, query.repositories));
				assert(failure && cast(GitMalformed) failure && failure.msg.canFind("truncated git output"), failure ? failure.msg : command);
			}
		}
	}
}

unittest // A cat-file result is provisional through the last card exchange.
{
	import core.sys.posix.sys.stat : chmod;
	import std.conv : octal;
	import std.exception : assertThrown;
	import std.file : write;
	import std.path : buildPath;

	auto first = GitViewTestRepo("sha1");
	auto second = GitViewTestRepo("sha1");
	foreach (fixture; [&first, &second])
	{
		fixture.put("x", "before\n");
		fixture.put("y", "before\n");
	}
	auto parent = first.commit("Parent");
	assert(second.commit("Parent") == parent);
	foreach (fixture; [&first, &second])
	{
		fixture.put("x", "after\n");
		fixture.put("y", "after\n");
	}
	auto tip = first.commit("References " ~ parent);
	assert(second.commit("References " ~ parent) == tip);
	auto wrapper = buildPath(first.root, "git");
	auto outputFile = buildPath(first.root, "stdout");
	auto args = [first.repo, second.repo];

	void useWrapper(string process, string action)
	{
		write(wrapper, "#!/bin/sh\nrepo=\nprevious=\nfor arg do\n"
			~ "  if [ \"$previous\" = -C ]; then repo=$arg; fi\n"
			~ "  if [ \"$arg\" = '" ~ process ~ "' ] && [ \"$repo\" = '" ~ first.repo ~ "' ]; then\n"
			~ action ~ "\n  fi\n  previous=$arg\ndone\nexec '" ~ first.gitPath ~ "' \"$@\"\n");
		assert(chmod((wrapper ~ "\0").ptr, octal!755) == 0);
	}

	auto listing = first.git("show", "-z", "--raw", "--numstat", "--format=", "--no-abbrev", tip);
	auto boundaries = recordEnds(listing, '\0', [2, 2, 1, 1]);
	useWrapper("show", "cat '" ~ outputFile ~ "'\nexit 128");
	write(outputFile, listing[0 .. boundaries[$ - 2]]);
	assert(readGitCommitView(wrapper, tip, args).repository == second.repo);
	write(outputFile, listing[0 .. boundaries[$ - 2] + 1]);
	assertThrown!GitMalformed(readGitCommitView(wrapper, tip, args));

	useWrapper("--disambiguate=" ~ tip[0 .. 12], "cat '" ~ outputFile ~ "'\nexit 128");
	write(outputFile, tip ~ "\n");
	assert(readGitCommitView(wrapper, tip[0 .. 12], args).repository == second.repo);
	write(outputFile, tip);
	assertThrown!GitMalformed(readGitCommitView(wrapper, tip[0 .. 12], args));

	enum reply = "IFS= read -r oid || exit 1\nprintf '%s commit 10\\n' \"$oid\"\n";
	useWrapper("cat-file", reply ~ "exit 128");
	assert(readGitCommitView(wrapper, parent, args).repository == second.repo);
	useWrapper("cat-file", reply ~ reply ~ "exit 128");
	assert(readGitCommitView(wrapper, tip, args).repository == second.repo);
	useWrapper("cat-file", reply ~ reply ~ "printf 'unsolicited\\n'\nexit 0");
	assertThrown!GitMalformed(readGitCommitView(wrapper, tip, args));
}

unittest // Patch early stop applies only to a row rendered by git show.
{
	import core.sys.posix.sys.stat : chmod;
	import std.conv : octal;
	import std.exception : assertThrown;
	import std.file : write;
	import std.path : buildPath;
	auto fixture = GitViewTestRepo("sha1");
	fixture.put("x", "before\n");
	fixture.put("other", "before\n");
	auto base = fixture.commit("Parent");
	fixture.put("x", "after\n");
	auto tip = fixture.commit("Child");
	auto query = fixture.fileQuery(tip, "x");
	auto wrapper = buildPath(fixture.root, "git");
	auto outputFile = buildPath(fixture.root, "stdout");
	write(wrapper, "#!/bin/sh\nfor arg do\n"
		~ "  if [ \"$arg\" = show ] || [ \"$arg\" = diff ]; then cat '" ~ outputFile ~ "'; exit 128; fi\n"
		~ "done\nexec '" ~ fixture.gitPath ~ "' \"$@\"\n");
	assert(chmod((wrapper ~ "\0").ptr, octal!755) == 0);
	enum extra = "\ndiff --git garbage\n";
	write(outputFile, fixture.git("show", "--format=", "--full-index", "-p", tip, "--", "x") ~ extra);
	assert(readGitFileDiff(wrapper, query).hunks == [GitDiffHunk(1, 1, 1, 1, ["-before", "+after"])]);
	query.oldPath = "other";
	write(outputFile, fixture.git("diff", "--full-index", "-p", base ~ ":other", tip ~ ":x", "--") ~ extra);
	assertThrown!GitMalformed(readGitFileDiff(wrapper, query));
}

unittest // Large hint-driven lookups pump stdin alongside stdout.
{
	import core.sys.posix.sys.stat : chmod;
	import std.conv : octal;
	import std.file : write;
	import std.format : format;
	import std.path : buildPath;
	import std.array : appender;

	auto fixture = GitViewTestRepo("sha1");
	fixture.put("file", "content\n");
	auto oid = fixture.commit("Commit");
	auto prefix = oid[0 .. 4];
	fixture.git("config", "core.disambiguate", "committish");
	auto names = buildPath(fixture.root, "names");
	auto wrapper = buildPath(fixture.root, "git");
	auto output = appender!string;
	output.put(oid ~ "\n");
	foreach (i; 0 .. 10_000)
	{
		auto candidate = prefix ~ format("%036x", i);
		if (candidate != oid)
			output.put(candidate ~ "\n");
	}
	write(names, output.data);
	write(wrapper, "#!/bin/sh\nfor arg do\n"
		~ "  if [ \"$arg\" = '--disambiguate=" ~ prefix ~ "' ]; then exec cat '" ~ names ~ "'; fi\n"
		~ "  if [ \"$arg\" = cat-file ]; then\n"
		~ "    while IFS= read -r query; do\n"
		~ "      case \"$query\" in\n"
		~ "        '" ~ oid ~ "'|'" ~ oid ~ "^{commit}') printf '%s commit 10\\n' '" ~ oid ~ "' ;;\n"
		~ "        *) printf '%s missing\\n' \"$query\" ;;\n"
		~ "      esac\n    done\n    exit 0\n  fi\ndone\nexec '" ~ fixture.gitPath ~ "' \"$@\"\n");
	assert(chmod((wrapper ~ "\0").ptr, octal!755) == 0);
	assert(readGitCommitView(wrapper, prefix, [fixture.repo]).hash == oid);
}

unittest // Raw and numstat records validate identities before sanitizing paths.
{
	import std.exception : assertThrown;
	enum a = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
	enum b = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
	enum rename = ":100644 100644 " ~ a ~ " " ~ b ~ " R097\0old\0new\0";
	enum binary = ":000000 100644 " ~ zeroOid ~ " " ~ b ~ " A\0bin\xFF\0";
	enum stat = "1\t2\t\0old\0new\0";
	auto files = parseDiffTreeListing(rename ~ binary ~ stat ~ "-\t-\tbin\xFF\0");
	assert(files == [
		GitChangedFile(GitChangeStatus.renamed, "new", "old", "100644", "100644", a, b, false, 1, 2),
		GitChangedFile(GitChangeStatus.added, "bin\uFFFD", null, "000000", "100644", zeroOid, b, true, 0, 0, true),
	]);
	assertThrown(parseDiffTreeListing(":100644 100644 " ~ a ~ " " ~ b ~ " R100\0\0new\0" ~ "1\t2\tnew\0"));
	assertThrown(parseDiffTreeListing(rename));
	assertThrown(parseDiffTreeListing(rename ~ stat ~ stat));
	assertThrown(parseDiffTreeListing(rename ~ "1\t2\t\0old\0other\0"));
	assertThrown(parseDiffTreeListing(binary ~ "-\t2\tbin\xFF\0"));
	foreach (raw; [":100600 100644 " ~ a ~ " " ~ b ~ " M",
		":100644 100644 abc " ~ b ~ " M",
		":000000 100644 " ~ a ~ " " ~ b ~ " A",
		":100644 100755 " ~ a ~ " " ~ b ~ " T",
		":100644 120000 " ~ a ~ " " ~ b ~ " M"])
		assertThrown(parseDiffTreeListing(raw ~ "\0name\0" ~ "1\t2\tname\0"));
	assertThrown!GitMalformed(parseObjectReply(a, a ~ " bogus 27"));
	assertThrown!GitMalformed(parseObjectReply(a, a ~ " commit +27"));
}

unittest // A patch validates the pair and accepts only known headers and counted hunks.
{
	import std.exception : assertThrown;
	enum a = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
	enum b = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
	enum prefix = "diff --git a/file b/file\n";
	enum index = "index " ~ a ~ ".." ~ b ~ " 100644\n";
	enum paths = "--- a/file\n+++ b/file\n";
	GitDiffHunk[] parse(string patch)
	{
		GitDiffHunk[] hunks;
		bool binary;
		size_t budget = 1024;
		auto git = new GitProcess(patch);
		exchange(git, () { readSection(git, budget, FilePair("100644", "100644", a, b), "file", "file", hunks, binary); });
		git.finish();
		return hunks;
	}
	auto hunks = parse(prefix ~ index ~ paths ~ "@@ -2 +2,2 @@ title\n-old\n"
		~ "+new\n+extra\n@@ -10,0 +12 @@\n+last\n"
		~ "\\ No newline at end of file\n");
	assert(hunks == [
		GitDiffHunk(2, 1, 2, 2, ["-old", "+new", "+extra"]),
		GitDiffHunk(10, 0, 12, 1, ["+last"]),
	]);
	assertThrown(parse("garbage\n" ~ prefix ~ index));
	assertThrown(parse(prefix ~ index ~ "unknown header\n"));
	assert(parse(prefix ~ index).empty);
	assertThrown(parse(prefix ~ "index " ~ b ~ ".." ~ b ~ " 100644\n"));
	assertThrown(parse(prefix ~ index ~ paths ~ "@@ invalid @@\n"));
	assertThrown(parse(prefix ~ index ~ paths ~ "@@ -1 +1 @@\n-old\n"));
	assertThrown(parse(prefix ~ index ~ paths ~ "@@ -1 +1 @@\n\n"));
}

unittest // Message hashes are bounded ASCII tokens in first appearance order.
{
	import std.array : join, replicate;
	import std.format : format;

	assert(messageHashCandidates("fix abc1234 (see DEADBEEF00) 0xabc1234 fix_abc1234 abc1234z "
		~ "abc1234. " ~ "a".replicate(41) ~ " abc1234") == ["abc1234", "DEADBEEF00"]);
	assert(messageHashCandidates("r:0123456.") == ["0123456"]);
	string[] candidates;
	foreach (i; 0 .. 65)
		candidates ~= format("%07x", i);
	assert(messageHashCandidates(candidates.join(" ")) == candidates[0 .. 64]);
}

unittest // The version floor accepts vendor suffixes and reports invalid versions.
{
	import std.exception : collectException;

	foreach (versionText; ["2.56.0", "2.31.0", "2.39.5 (Apple Git-154)", "2.45.0.windows.1"])
		parseGitVersion("git version " ~ versionText ~ "\n");
	auto old = collectException(parseGitVersion("git version 2.30.9"));
	assert(old && old.msg.canFind("older than 2.31"));
	foreach (output; ["hub version 1", ""])
	{
		auto invalid = collectException(parseGitVersion(output));
		assert(invalid && invalid.msg.canFind("unrecognised"));
	}
}

version (unittest) package(cydo) struct GitViewTestRepo
{
	import cydo.foundation.testing : TestDir;
	import std.file : exists, write;
	import std.path : buildPath, dirName;

	private TestDir scratch;
	string gitPath;
	string root;
	string repo;

	this(string objectFormat)
	{
		gitPath = environment.get("CYDO_TEST_GIT_BIN", "");
		assert(isAbsolute(gitPath) && exists(gitPath),
			"CYDO_TEST_GIT_BIN must name an existing absolute path. "
			~ "Set CYDO_TEST_GIT_BIN to the absolute path of git before running dub test.");
		scratch = TestDir("gv");
		root = scratch.path;
		repo = buildPath(root, "repo");
		git("init", "--initial-branch=main", "--object-format=" ~ objectFormat);
	}

	string git(string[] args...)
	{
		auto result = execute([gitPath, "-c", "user.name=CyDo Test", "-c", "user.email=test@example.com"]
			~ (args[0] == "init" ? args ~ repo : ["-C", repo] ~ args),
			["PATH": dirName(gitPath), "LC_ALL": "C", "GIT_CONFIG_GLOBAL": "/dev/null",
			 "GIT_CONFIG_NOSYSTEM": "1", "GIT_AUTHOR_DATE": "1112911993 +0200",
			 "GIT_COMMITTER_DATE": "1112911993 -0530"], Config.newEnv);
		assert(result.status == 0, result.output);
		return result.output.strip;
	}

	void put(string path, string bytes)
	{
		write(buildPath(repo, path), bytes);
	}

	string commit(string message)
	{
		git("add", "-A");
		git("commit", "-m", message);
		return git("rev-parse", "HEAD");
	}

	string object(string type, string bytes)
	{
		auto input = buildPath(root, "object-input");
		write(input, bytes);
		return git("hash-object", "-w", "--literally", "-t", type, input);
	}

	string rawCommit(string tree, string extraHeaders, string message)
	{
		return object("commit", "tree " ~ tree ~ "\nauthor A <a@x> 1112911993 +0200\n"
			~ "committer C <c@x> 1112911993 -0530\n" ~ extraHeaders ~ "\n" ~ message);
	}

	GitCommitView view(string hash, size_t cap = showMaxBytes)
	{
		return readGitCommitView(gitPath, hash, [repo], cap);
	}

	GitCommitFileQuery fileQuery(string hash, string path, string oldPath = null)
	{
		foreach (row; view(hash).files)
			if (row.path == path && row.old_path == oldPath)
				return GitCommitFileQuery(repo, hash, path, row.old_mode, row.new_mode,
					row.old_oid, row.new_oid, oldPath);
		throw new Exception("fixture has no change for " ~ path);
	}

	GitFileDiff diff(string hash, string path, string oldPath = null, size_t cap = maxDiffBytes)
	{
		return readGitFileDiff(gitPath, fileQuery(hash, path, oldPath), cap);
	}
}

unittest // Required Git strings remain strings even when the source text is empty.
{
	import std.json : JSONType, parseJSON;

	auto fixture = GitViewTestRepo("sha1");
	fixture.put("file", "line\n");
	auto commit = fixture.commit("One line");
	auto tree = fixture.git("rev-parse", "HEAD^{tree}");
	auto emptyCommit = fixture.object("commit", "tree " ~ tree ~ "\nauthor  <> 1112911993 +0200\n"
		~ "committer  <> 1112911993 +0200\n\n");
	foreach (oid; [commit, emptyCommit])
	{
		auto wire = toJson(fixture.view(oid));
		foreach (payload; [wire, toJson(jsonParse!GitCommitView(wire))])
		{
			auto value = payload.parseJSON;
			foreach (key; ["repository", "hash", "subject", "body"])
				assert(value[key].type == JSONType.string, payload);
			assert(value["body"].str == "", payload);
			foreach (person; ["author", "committer"])
				foreach (key; ["name", "email", "date"])
					assert(value[person][key].type == JSONType.string, payload);
			foreach (file; value["files"].array)
				foreach (key; ["path", "old_mode", "new_mode", "old_oid", "new_oid"])
					assert(file[key].type == JSONType.string, payload);
			if (oid == emptyCommit)
				assert(value["subject"].str == "" && value["author"]["name"].str == ""
					&& value["author"]["email"].str == "", payload);
		}
	}
	auto patch = parseJSON(toJson(fixture.diff(commit, "file")));
	assert(patch["hunks"][0]["lines"][0].type == JSONType.string);
}

unittest // A Markdown diff includes complete blob texts alongside the existing patch.
{
	auto fixture = GitViewTestRepo("sha1");
	enum outsideContext = "# Café\n\n";
	enum context = "first\nsecond\nthird\n";
	enum before = outsideContext ~ context ~ "before\n";
	enum after = outsideContext ~ context ~ "after\n";
	fixture.put("README.md", before);
	fixture.commit("Original document");
	fixture.put("README.md", after);
	auto diff = fixture.diff(fixture.commit("Edit document"), "README.md");
	assert(diff.kind == GitFileDiffKind.text);
	assert(diff.hunks == [GitDiffHunk(3, 4, 3, 4, [" first", " second", " third", "-before", "+after"])]);
	assert(!diff.texts.isNull && diff.texts.get == GitFileTexts(before, after));
	auto decoded = jsonParse!GitFileDiff(toJson(diff));
	assert(!decoded.texts.isNull && decoded.texts.get == diff.texts.get);
}

unittest // A blob over the text cap leaves the line diff available.
{
	import std.array : replicate;
	import std.json : JSONType, parseJSON;

	auto fixture = GitViewTestRepo("sha1");
	auto context = "line\n".replicate(maxTextBytes / 5);
	fixture.put("large.md", context ~ "old\n");
	fixture.commit("Original document");
	fixture.put("large.md", context ~ "new!\n");
	auto diff = fixture.diff(fixture.commit("Edit document"), "large.md");
	auto start = maxTextBytes / 5 - 2;
	assert(diff.kind == GitFileDiffKind.text);
	assert(diff.hunks == [GitDiffHunk(start, 4, start, 4, [" line", " line", " line", "-old", "+new!"])]);
	assert(diff.texts.isNull);

	auto wire = toJson(diff);
	auto value = parseJSON(wire);
	auto texts = "texts" in value.object;
	assert(texts is null || texts.type == JSONType.null_);
	auto decoded = jsonParse!GitFileDiff(wire);
	assert(decoded.kind == diff.kind && decoded.hunks == diff.hunks && decoded.texts.isNull);
}

unittest // Legacy git diff responses can omit the blob texts.
{
	auto diff = jsonParse!GitFileDiff(`{"kind":"text","hunks":[]}`);
	assert(diff.kind == GitFileDiffKind.text && diff.hunks.empty && diff.texts.isNull);
}

unittest // File and directory changes select the exact listed paths in either direction.
{
	import std.exception : collectException;
	import std.file : mkdir, remove, rmdir;
	import std.path : buildPath;

	auto fixture = GitViewTestRepo("sha1");
	auto x = buildPath(fixture.repo, "x");
	fixture.put("x", "original file\n");
	fixture.commit("File");
	remove(x);
	mkdir(x);
	fixture.put("x/one", "first child\n");
	fixture.put("x/two", "second child\n");
	auto directory = fixture.commit("Directory");
	assert(fixture.diff(directory, "x").hunks[0].lines == ["-original file"]);
	assert(fixture.diff(directory, "x/one").hunks[0].lines == ["+first child"]);
	remove(buildPath(x, "one"));
	remove(buildPath(x, "two"));
	rmdir(x);
	fixture.put("x", "replacement file\n");
	auto file = fixture.commit("File again");
	assert(fixture.diff(file, "x").hunks[0].lines == ["+replacement file"]);
	assert(fixture.diff(file, "x/one").hunks[0].lines == ["-first child"]);
	auto query = fixture.fileQuery(file, "x");
	query.path = "x/missing";
	auto missing = collectException(readGitFileDiff(fixture.gitPath, query));
	assert(missing && missing.msg == "the commit has no change for x/missing");
}

unittest // Renames can cross a directory boundary without selecting a sibling.
{
	import std.file : mkdir, rename;
	import std.path : buildPath;

	auto fixture = GitViewTestRepo("sha1");
	fixture.put("x", "same content\n");
	fixture.commit("File");
	rename(buildPath(fixture.repo, "x"), buildPath(fixture.root, "move"));
	mkdir(buildPath(fixture.repo, "x"));
	rename(buildPath(fixture.root, "move"), buildPath(fixture.repo, "x/y"));
	fixture.put("x/sibling", "sibling\n");
	auto commit = fixture.commit("Move file into directory");
	auto files = fixture.view(commit).files;
	assert(files.length == 2);
	import std.algorithm : any;
	assert(files.any!(file => file.status == GitChangeStatus.renamed
		&& file.old_path == "x" && file.path == "x/y"));
	assert(fixture.diff(commit, "x/y", "x").kind == GitFileDiffKind.no_content_change);
	assert(fixture.diff(commit, "x/sibling").hunks[0].lines == ["+sibling"]);
}

unittest // Filtering the patch cannot turn a listed addition or deletion into a rename.
{
	import std.algorithm : any;
	import std.file : mkdir, remove, rename, rmdir;
	import std.path : buildPath;

	auto fixture = GitViewTestRepo("sha1");
	auto x = buildPath(fixture.repo, "x");
	auto child = buildPath(x, "z");
	fixture.put("x", "identical\n");
	fixture.put("z", "identical\n");
	fixture.commit("Two identical files");

	remove(x);
	mkdir(x);
	rename(buildPath(fixture.repo, "z"), child);
	auto deletion = fixture.commit("Delete x and move z to x/z");
	auto deletedRows = fixture.view(deletion).files;
	assert(deletedRows.length == 2);
	assert(deletedRows.any!(row => row.status == GitChangeStatus.deleted && row.path == "x"));
	assert(deletedRows.any!(row => row.status == GitChangeStatus.renamed && row.path == "x/z" && row.old_path == "z"));
	assert(fixture.diff(deletion, "x").hunks == [GitDiffHunk(1, 1, 0, 0, ["-identical"])]);
	assert(fixture.diff(deletion, "x/z", "z").kind == GitFileDiffKind.no_content_change);

	rename(child, buildPath(fixture.repo, "a"));
	rmdir(x);
	fixture.put("x", "identical\n");
	auto addition = fixture.commit("Add x and move x/z to a");
	auto addedRows = fixture.view(addition).files;
	assert(addedRows.length == 2);
	assert(addedRows.any!(row => row.status == GitChangeStatus.added && row.path == "x"));
	assert(addedRows.any!(row => row.status == GitChangeStatus.renamed && row.path == "a" && row.old_path == "x/z"));
	assert(fixture.diff(addition, "x").hunks == [GitDiffHunk(0, 0, 1, 1, ["+identical"])]);
	assert(fixture.diff(addition, "a", "x/z").kind == GitFileDiffKind.no_content_change);
}

unittest // Both sections of a type change contribute to the file's patch.
{
	import std.file : remove, symlink;
	import std.path : buildPath;

	auto fixture = GitViewTestRepo("sha1");
	fixture.put("x", "file contents\n");
	fixture.commit("File");
	auto x = buildPath(fixture.repo, "x");
	remove(x);
	symlink("link target", x);
	auto commit = fixture.commit("Symlink");
	auto hunks = fixture.diff(commit, "x").hunks;
	assert(hunks.length == 2 && hunks[0].lines == ["-file contents"] && hunks[1].lines == ["+link target"]);
}

unittest // A file-to-gitlink type change includes the subproject commit.
{
	auto fixture = GitViewTestRepo("sha1");
	fixture.put("x", "file contents\n");
	auto parent = fixture.commit("File");
	fixture.git("update-index", "--cacheinfo", "160000," ~ parent ~ ",x");
	fixture.git("commit", "-m", "Gitlink");
	auto commit = fixture.git("rev-parse", "HEAD");
	auto diff = fixture.diff(commit, "x");
	assert(diff.hunks.length == 2 && diff.hunks[0].lines == ["-file contents"]
		&& diff.hunks[1].lines == ["+Subproject commit " ~ parent]);
	assert(diff.texts.isNull);
}

unittest // Nested repositories and diff config cannot change the path basis or patch framing.
{
	import std.file : mkdir;
	import std.path : buildPath;

	auto fixture = GitViewTestRepo("sha1");
	auto nested = buildPath(fixture.repo, "sub");
	mkdir(nested);
	foreach (name; ["a*", ":(glob)*", ":(name)", "x)y"])
		fixture.put("sub/" ~ name, "before\n\ncontext\n");
	fixture.put("outside", "before\n");
	fixture.commit("Before");
	foreach (name; ["a*", ":(glob)*", ":(name)", "x)y"])
		fixture.put("sub/" ~ name, "after " ~ name ~ "\n\ncontext\n");
	fixture.put("outside", "after\n");
	auto commit = fixture.commit("After");
	auto expected = fixture.view(commit).files;
	GitCommitFileQuery[] queries;
	foreach (name; ["a*", ":(glob)*", ":(name)", "x)y"])
		queries ~= fixture.fileQuery(commit, "sub/" ~ name);
	string[string] config = [
		"diff.suppressBlankEmpty": "true", "diff.suppress-blank-empty": "true",
		"diff.relative": "true", "diff.noprefix": "true", "diff.mnemonicPrefix": "true",
		"color.diff": "always", "diff.renames": "false", "core.quotePath": "false",
		"diff.submodule": "log", "diff.orderFile": "/dev/null", "format.pretty": "nosuchalias",
		"diff.srcPrefix": "x/", "diff.dstPrefix": "y/", "color.ui": "always",
		"diff.colorMoved": "zebra", "diff.wsErrorHighlight": "all", "core.abbrev": "7",
		"log.showSignature": "true", "log.decorate": "full", "pretty.y": "format:%H",
		"i18n.logOutputEncoding": "ISO-8859-1", "notes.displayRef": "refs/notes/*",
	];
	fixture.git("notes", "add", "-m", "This note must stay out of parsed stdout", commit);
	auto included = buildPath(fixture.root, "included-config");
	foreach (key, value; config)
		fixture.git("config", "-f", included, key, value);
	fixture.git("config", "include.path", included);
	assert(readGitCommitView(fixture.gitPath, commit, [nested]).files == expected);
	foreach (query; queries)
	{
		query.repository = nested;
		auto patch = readGitFileDiff(fixture.gitPath, query);
		assert(patch.hunks.length == 1);
		assert(patch.hunks[0].lines == ["-before", "+after " ~ query.path[4 .. $], " ", " context"]);
	}
}

unittest // Real commit listings and per-file patches include rename, binary and mode changes.
{
	import core.sys.posix.sys.stat : chmod;
	import std.conv : octal;
	import std.exception : collectException;
	import std.file : remove;
	import std.path : buildPath;

	auto fixture = GitViewTestRepo("sha1");
	enum context = "stable first line\nstable second line\nstable third line\n";
	fixture.put("old", context ~ "before\n");
	fixture.put("modify", "before\n");
	fixture.put("mode", "unchanged\n");
	fixture.put("removed", "delete me\n");
	auto rootCommit = fixture.commit("Root");
	auto root = fixture.view(rootCommit[0 .. 12]);
	auto added = fixture.diff(rootCommit, "removed");
	assert(!added.texts.isNull && added.texts.get == GitFileTexts("", "delete me\n"));
	assert(root.hash == rootCommit && root.parents.length == 0 && root.total_files == 4);
	foreach (file; root.files)
		assert(file.status == GitChangeStatus.added && file.deleted == 0);
	assert(root.author == GitPerson("CyDo Test", "test@example.com", "2005-04-08T00:13:13+02:00"));
	assert(root.committer == GitPerson("CyDo Test", "test@example.com", "2005-04-07T16:43:13-05:30"));

	fixture.git("mv", "old", "new");
	fixture.put("new", context ~ "after\n");
	fixture.put("modify", "after\nextra\n");
	fixture.put("binary", "\0\xFF");
	assert(chmod((buildPath(fixture.repo, "mode") ~ "\0").ptr, octal!755) == 0);
	remove(buildPath(fixture.repo, "removed"));
	auto change = fixture.commit("Change files");
	auto view = fixture.view(change);
	assert(view.parents == [rootCommit] && view.total_files == 5);
	GitChangedFile[string] files;
	foreach (file; view.files)
		files[file.path] = file;
	assert(files["new"].status == GitChangeStatus.renamed && files["new"].old_path == "old");
	assert(files["binary"].status == GitChangeStatus.added && files["binary"].binary);
	assert(files["modify"].status == GitChangeStatus.modified
		&& files["modify"].added == 2 && files["modify"].deleted == 1);
	assert(files["mode"].old_mode == "100644" && files["mode"].new_mode == "100755");

	auto rename = fixture.diff(change, "new", "old");
	assert(rename.kind == GitFileDiffKind.text);
	assert(rename.hunks == [GitDiffHunk(1, 4, 1, 4,
		[" stable first line", " stable second line", " stable third line", "-before", "+after"])]);
	assert(!rename.texts.isNull && rename.texts.get == GitFileTexts(context ~ "before\n", context ~ "after\n"));
	auto binary = fixture.diff(change, "binary");
	assert(binary.kind == GitFileDiffKind.binary && binary.texts.isNull);
	assert(fixture.diff(change, "modify", null, 1).kind == GitFileDiffKind.too_large);
	auto mode = fixture.diff(change, "mode");
	assert(mode.kind == GitFileDiffKind.no_content_change && mode.texts.isNull);
	auto removed = fixture.diff(change, "removed");
	assert(removed.hunks == [GitDiffHunk(1, 1, 0, 0, ["-delete me"])]);
	assert(!removed.texts.isNull && removed.texts.get == GitFileTexts("delete me\n", ""));
	auto abbreviated = collectException(readGitFileDiff("/no-git", GitCommitFileQuery(fixture.repo, change[0 .. 8], "new",
		"100644", "100644", change, change)));
	assert(abbreviated && abbreviated.msg.canFind("full lowercase SHA-1"));
	auto overflow = collectException(fixture.view(change, 1));
	assert(overflow && overflow.msg.canFind("too much to list"));
}

unittest // Typed lookup failures keep the cat-file stream usable for the next object.
{
	import std.array : replicate;
	import std.exception : collectException;
	import std.string : toUpper;

	auto fixture = GitViewTestRepo("sha1");
	fixture.put("file", "content\n");
	auto first = fixture.commit("First");
	auto tree = fixture.git("rev-parse", "HEAD^{tree}");
	fixture.git("tag", "-a", "annotated", "-m", "Tag");
	auto tag = fixture.git("rev-parse", "annotated");
	// These two blob contents share the seven-digit SHA-1 prefix 27944eb.
	auto collision1 = fixture.object("blob", "cydo collision 6028");
	auto collision2 = fixture.object("blob", "cydo collision 9752");
	assert(collision1 != collision2 && collision1[0 .. 7] == collision2[0 .. 7]);
	auto blob = fixture.object("blob", "b".replicate(maxCommitObjectBytes + 1));
	auto huge = fixture.rawCommit(tree, "", "x".replicate(maxCommitObjectBytes + 1));
	auto encoded = fixture.rawCommit(tree, "encoding ISO-8859-1\n", "caf\xE9\n");
	enum unknown = "1234567";
	auto abbreviated = first[0 .. 12];
	fixture.put("file", "updated\n");
	auto second = fixture.commit(abbreviated ~ "\n\n" ~ blob[0 .. 12] ~ " " ~ tree ~ " "
		~ unknown ~ " " ~ collision1[0 .. 7] ~ " " ~ abbreviated.toUpper);
	fixture.git("branch", second[0 .. 8], first);

	auto objects = new RepositoryObjects(fixture.gitPath, fixture.repo);
	scope (exit) objects.close();
	auto ambiguous = objects.resolve([collision1[0 .. 4]])[collision1[0 .. 4]];
	assert(ambiguous.kind == ResolutionKind.ambiguous && ambiguous.reason.canFind("is ambiguous"));
	auto missing = objects.resolve([unknown])[unknown];
	assert(missing.kind == ResolutionKind.missing && missing.reason == "unknown object");
	foreach (type, hash; ["tree": tree, "tag": tag, "blob": blob])
	{
		auto result = objects.resolve([hash])[hash];
		assert(result.kind == ResolutionKind.notACommit && result.reason.canFind("is a " ~ type));
	}
	auto tooLarge = objects.resolve([huge])[huge];
	assert(tooLarge.kind == ResolutionKind.tooLarge && tooLarge.reason.canFind("1 MiB"));
	auto shadow = objects.resolve([second[0 .. 8]])[second[0 .. 8]];
	assert(shadow.kind == ResolutionKind.commit && shadow.oid == second);
	objects.finish();
	auto view = fixture.view(second);
	assert(view.hash == second);
	assert(view.message_references == [
		GitMessageReference(abbreviated, first), GitMessageReference(abbreviated.toUpper, first),
	]);
	assert(fixture.view(encoded).subject == "caf\u00E9");
	auto unresolved = collectException(fixture.view(unknown));
	assert(unresolved && unresolved.msg.canFind(fixture.repo ~ ": unknown object"));
}

unittest // Repository failures identify the repository and permit fallback.
{
	import std.exception : collectException;
	import std.file : mkdir, write;
	import std.path : buildPath;

	auto fixture = GitViewTestRepo("sha1");
	fixture.put("file", "content\n");
	auto hash = fixture.commit("Root");
	auto nonrepo = buildPath(fixture.root, "not-a-repo");
	mkdir(nonrepo);
	auto malformed = buildPath(fixture.root, "malformed");
	mkdir(malformed);
	write(buildPath(malformed, ".git"), "xy");
	auto missing = buildPath(fixture.root, "missing");
	foreach (repository; [nonrepo, missing, malformed])
	{
		auto failure = collectException(readGitCommitView(fixture.gitPath, hash, [repository]));
		assert(failure && failure.msg.canFind(repository ~ ":"), repository);
	}
	assert(readGitCommitView(fixture.gitPath, hash, [nonrepo, fixture.repo]).repository == fixture.repo);
}

unittest // A card keeps walking after metadata and listing failures.
{
	import std.exception : collectException;
	import std.path : buildPath;

	auto first = GitViewTestRepo("sha1");
	auto second = GitViewTestRepo("sha1");
	first.put("file", "same\n");
	second.put("file", "same\n");
	auto oid = first.commit("Same");
	assert(second.commit("Same") == oid);
	auto repos = [first.repo, second.repo];
	foreach (key, value; ["log.showRoot": "invalid", "diff.orderFile": buildPath(first.root, "missing-order")])
	{
		first.git("config", key, value);
		assert(readGitCommitView(first.gitPath, oid, repos).repository == second.repo);
		second.git("config", key, value);
		auto failure = collectException(readGitCommitView(first.gitPath, oid, repos));
		assert(failure && failure.msg.startsWith(first.repo ~ ": git "));
		assert(failure.msg.canFind("\n" ~ second.repo ~ ": git "));
		first.git("config", "--unset", key);
		second.git("config", "--unset", key);
	}

	enum corrupt = "author A <a@x> 1112911993 +0200\ncommitter C <c@x> 1112911993 +0200\n\nno tree";
	auto bad = first.object("commit", corrupt);
	assert(second.object("commit", corrupt) == bad);
	second.git("replace", bad, oid);
	assert(readGitCommitView(first.gitPath, bad, repos).repository == second.repo);
}

unittest // SHA-256 repositories and full IDs have an explicit unsupported-format result.
{
	import std.exception : collectException;

	auto fixture = GitViewTestRepo("sha256");
	fixture.put("file", "content\n");
	auto hash = fixture.commit("SHA-256 root");
	assert(hash.length == 64);
	auto objects = new RepositoryObjects(fixture.gitPath, fixture.repo);
	scope (exit) objects.close();
	foreach (reference; [hash, hash[0 .. 12]])
	{
		auto resolution = objects.resolve([reference])[reference];
		assert(resolution.kind == ResolutionKind.unsupportedObjectFormat);
		assert(resolution.reason.canFind("SHA-256"));
		auto failure = collectException(fixture.view(reference));
		assert(failure && failure.msg.canFind("SHA-256"));
	}
	objects.finish();
}

unittest // Replace refs and grafts change the displayed history.
{
	import std.file : write;
	import std.path : buildPath;

	auto fixture = GitViewTestRepo("sha1");
	fixture.put("base", "base\n");
	auto root = fixture.commit("Root");
	fixture.git("checkout", "-b", "side");
	fixture.put("side", "side\n");
	auto side = fixture.commit("Side");
	fixture.git("checkout", "main");
	fixture.put("main", "main\n");
	auto main = fixture.commit("Main");
	fixture.git("merge", "--no-ff", "-m", "Merge", "side");
	auto merge = fixture.git("rev-parse", "HEAD");
	auto view = fixture.view(merge);
	assert(view.parents == [main, side]);
	assert(view.files.length == 1 && view.files[0].path == "side");
	assert(fixture.diff(merge, "side").hunks == [GitDiffHunk(0, 0, 1, 1, ["+side"])]);

	fixture.git("replace", merge, root);
	write(buildPath(fixture.repo, ".git", "info", "grafts"), merge ~ "\n");
	auto replaced = fixture.view(merge);
	assert(replaced.hash == merge && replaced.subject == "Root");
	assert(replaced.parents.empty && replaced.files.length == 1 && replaced.files[0].path == "base");
	assert(fixture.diff(merge, "base").hunks == [GitDiffHunk(0, 0, 1, 1, ["+base"])]);
	fixture.git("replace", "-d", merge);
	write(buildPath(fixture.repo, ".git", "info", "grafts"), merge ~ " " ~ root ~ "\n");
	assert(fixture.view(merge).parents == [root]);
	assert(fixture.view(merge).files.length == 2);
}

unittest // A shallow boundary is displayed as a root.
{
	import std.exception : collectException;
	import std.path : buildPath;

	auto fixture = GitViewTestRepo("sha1");
	fixture.put("file", "before\n");
	auto parent = fixture.commit("Parent");
	fixture.put("file", "after\n");
	auto tip = fixture.commit("Tip");
	auto shallow = buildPath(fixture.root, "shallow");
	fixture.git("clone", "--depth=1", "file://" ~ fixture.repo, shallow);
	auto boundary = readGitCommitView(fixture.gitPath, tip, [shallow]);
	assert(boundary.parents.empty && boundary.files.length == 1);
	assert(boundary.files[0].status == GitChangeStatus.added);
}

unittest // The listing reports the true total when it truncates the file array.
{
	import std.format : format;

	auto fixture = GitViewTestRepo("sha1");
	fixture.put("z-text", "old line\n");
	fixture.commit("Before");
	foreach (i; 0 .. 1000)
		fixture.put(format("file-%04d", i), "content\n");
	fixture.put("z-binary", "\x00\x01");
	fixture.put("z-text", "new line\nsecond line\n");
	auto view = fixture.view(fixture.commit("Many files"));
	assert(view.total_files == 1002 && view.files.length == 1000);
	assert(view.total_added == 1002 && view.total_deleted == 1);
	assert(view.files[0].path == "file-0000" && view.files[$ - 1].path == "file-0999");
}

unittest // Paths containing wildcard or pathspec syntax are literal.
{
	auto fixture = GitViewTestRepo("sha1");
	fixture.put("a*", "literal wildcard\n");
	fixture.put("ab", "other file\n");
	fixture.put(":(glob)*", "literal magic\n");
	auto hash = fixture.commit("Literal paths");
	assert(fixture.diff(hash, "a*").hunks == [GitDiffHunk(0, 0, 1, 1, ["+literal wildcard"])]);
	assert(fixture.diff(hash, ":(glob)*").hunks == [GitDiffHunk(0, 0, 1, 1, ["+literal magic"])]);
}

unittest // An empty textconv patch still requires the expected pair.
{
	import core.sys.posix.sys.stat : chmod;
	import std.array : replicate;
	import std.conv : octal;
	import std.exception : collectException;
	import std.file : remove, write;
	import std.path : buildPath;

	auto fixture = GitViewTestRepo("sha1");
	fixture.put(".gitattributes", "* diff=x\n");
	auto body = "common line\n".replicate(40);
	fixture.put("file", body);
	fixture.commit("Root");
	fixture.put("file", body ~ "changed\n");
	auto modify = fixture.commit("Modify");
	remove(buildPath(fixture.repo, "file"));
	fixture.put("rename", body ~ "renamed and changed\n");
	auto rename = fixture.commit("Rename");
	auto helper = buildPath(fixture.root, "convert");
	write(helper, "#!/bin/sh\nprintf 'same\\n'\n");
	assert(chmod((helper ~ "\0").ptr, octal!755) == 0);
	fixture.git("config", "diff.x.textconv", helper);
	auto queries = [fixture.fileQuery(modify, "file"), fixture.fileQuery(rename, "rename", "file")];
	foreach (query; queries)
	{
		assert(readGitFileDiff(fixture.gitPath, query).kind == GitFileDiffKind.no_content_change);
		query.newOid = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
		auto forged = collectException(readGitFileDiff(fixture.gitPath, query));
		assert(forged && forged.msg == "the commit has no change for " ~ query.path);
	}
}

unittest // The identity check rejects forged absences and invalid pairs.
{
	import std.exception : collectException;

	auto fixture = GitViewTestRepo("sha1");
	fixture.put("file", "before\n");
	fixture.commit("Before");
	fixture.put("file", "after\n");
	auto commit = fixture.commit("After");
	auto actual = fixture.fileQuery(commit, "file");
	auto addition = actual;
	addition.oldMode = "000000";
	addition.oldOid = zeroOid;
	auto deletion = actual;
	deletion.newMode = "000000";
	deletion.newOid = zeroOid;
	auto samePath = actual;
	samePath.oldPath = actual.path;
	foreach (query; [addition, deletion, samePath])
	{
		auto failure = collectException(readGitFileDiff(fixture.gitPath, query));
		assert(failure && failure.msg == "the commit has no change for file");
	}
}

unittest // An identical rename still checks the requested old path.
{
	import std.exception : collectException;
	import std.file : rename;
	import std.path : buildPath;

	auto fixture = GitViewTestRepo("sha1");
	fixture.put("old", "same\n");
	fixture.commit("Before");
	rename(buildPath(fixture.repo, "old"), buildPath(fixture.repo, "new"));
	auto commit = fixture.commit("Rename");
	auto query = fixture.fileQuery(commit, "new", "old");
	assert(readGitFileDiff(fixture.gitPath, query).kind == GitFileDiffKind.no_content_change);
	query.oldPath = "missing";
	auto failure = collectException(readGitFileDiff(fixture.gitPath, query));
	assert(failure && failure.msg == "the commit has no change for new");
}

unittest // An isolated identical rename has no patch even with different textconv drivers.
{
	import core.sys.posix.sys.stat : chmod;
	import std.conv : octal;
	import std.file : rename, write;
	import std.path : buildPath;

	auto fixture = GitViewTestRepo("sha1");
	fixture.put(".gitattributes", "old diff=old\nnew diff=new\n");
	fixture.put("old", "same\n");
	fixture.commit("Before");
	rename(buildPath(fixture.repo, "old"), buildPath(fixture.repo, "new"));
	auto commit = fixture.commit("Rename");
	auto query = fixture.fileQuery(commit, "new", "old");
	assert(query.oldOid == query.newOid && query.oldMode == query.newMode);
	assert(readGitFileDiff(fixture.gitPath, query) == GitFileDiff(GitFileDiffKind.no_content_change));

	foreach (driver, value; ["old": "OLD", "new": "NEW"])
	{
		auto helper = buildPath(fixture.root, driver);
		write(helper, "#!/bin/sh\nprintf '" ~ value ~ "\\n'\n");
		assert(chmod((helper ~ "\0").ptr, octal!755) == 0);
		fixture.git("config", "diff." ~ driver ~ ".textconv", helper);
	}
	auto whole = fixture.git("show", "--format=", "-p", commit);
	assert(whole.canFind("similarity index 100%") && whole.canFind("\n-OLD\n+NEW"), whole);
	assert(fixture.git("diff", "--full-index", query.commit ~ "^:old", query.commit ~ ":new", "--").empty);
	assert(readGitFileDiff(fixture.gitPath, query) == GitFileDiff(GitFileDiffKind.no_content_change));
}

unittest // Duplicate exact entries are malformed Git output.
{
	import std.exception : collectException;
	auto fixture = GitViewTestRepo("sha1");
	auto blob = fixture.object("blob", "same\n");
	auto entry = "100644 blob " ~ blob ~ "\tfile\n";
	// mktree accepts duplicate filenames, letting ls-tree emit both entries.
	auto tree = collect(gitAt(fixture.gitPath, fixture.repo) ~ ["mktree"], "git mktree failed", (GitProcess git) {
		size_t budget = 128;
		return git.line(budget);
	}, entry ~ entry);
	auto commit = fixture.rawCommit(tree, "", "Duplicate tree entry");
	auto query = GitCommitFileQuery(fixture.repo, commit, "file", "000000", "100644", zeroOid, blob);
	auto failure = collectException(readGitFileDiff(fixture.gitPath, query));
	assert(failure && failure.msg == "duplicate exact git tree entry for file");
}

unittest // A successful tree lookup and a failed lookup give distinct file answers.
{
	import std.exception : collectException;
	auto fixture = GitViewTestRepo("sha1");
	fixture.put("stable", "stable\n");
	fixture.put("edited", "before\n");
	fixture.commit("Before");
	fixture.put("edited", "after\n");
	auto head = fixture.commit("After");
	auto stable = fixture.git("rev-parse", "HEAD:stable");
	auto query = GitCommitFileQuery(fixture.repo, head, "stable", "100644", "100644", stable, stable);
	auto unchanged = collectException(readGitFileDiff(fixture.gitPath, query));
	assert(unchanged && unchanged.msg == "the commit has no change for stable");
	query = fixture.fileQuery(head, "edited");
	query.oldPath = "stable";
	query.oldOid = stable;
	assert(readGitFileDiff(fixture.gitPath, query).hunks[0].lines == ["-stable", "+after"]);

	auto missingTree = fixture.rawCommit("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "", "Missing tree");
	query = GitCommitFileQuery(fixture.repo, missingTree, "file", "000000", "100644", zeroOid, stable);
	auto unavailable = collectException(readGitFileDiff(fixture.gitPath, query));
	assert(unavailable && unavailable.msg.canFind("git could not read tree entry for file")
		&& unavailable.msg.canFind("fatal:"));
}

unittest // A tracked path matching the commit ID does not shadow the revision.
{
	auto fixture = GitViewTestRepo("sha1");
	fixture.put("file", "content\n");
	auto oid = fixture.commit("Original");
	fixture.put(oid, "revision artifact\n");
	fixture.commit("Track revision artifact");

	auto card = fixture.view(oid);
	assert(card.hash == oid && card.files.length == 1 && card.files[0].path == "file");
	assert(fixture.diff(oid, "file").hunks == [GitDiffHunk(0, 0, 1, 1, ["+content"])]);
}

unittest // Diff headers identify exact quoted and unquoted paths.
{
	import std.exception : collectException;
	import std.file : mkdir;
	import std.path : buildPath;

	auto fixture = GitViewTestRepo("sha1");
	mkdir(buildPath(fixture.repo, "x"));
	mkdir(buildPath(fixture.repo, "contains b"));
	auto names = ["x/y", "has space", "contains b/name", "quote\"and\tcontrol", "caf\u00e9"];
	foreach (name; names)
		fixture.put(name, "same contents\n");
	auto commit = fixture.commit("Root");
	foreach (name; names)
		assert(fixture.diff(commit, name).hunks == [GitDiffHunk(0, 0, 1, 1, ["+same contents"])]);
	auto query = fixture.fileQuery(commit, "x/y");
	query.path = "x";
	auto failure = collectException(readGitFileDiff(fixture.gitPath, query));
	assert(failure && failure.msg == "the commit has no change for x");
}

unittest // Git formats zero-offset identities with a Z or an explicit offset.
{
	auto fixture = GitViewTestRepo("sha1");
	fixture.put("file", "text\n");
	fixture.commit("Root");
	auto tree = fixture.git("rev-parse", "HEAD^{tree}");
	auto commit = fixture.object("commit", "tree " ~ tree ~ "\nauthor A <a@x> 1112911993 +0000\n"
		~ "committer A <a@x> 1112911993 +0000\n\nUTC date");
	auto expected = fixture.git("show", "-s", "--format=%aI", commit);
	assert(fixture.view(commit).author.date == expected);
}

unittest // Git's metadata format keeps subject whitespace and follows log.mailmap.
{
	import std.exception : collectException;

	auto fixture = GitViewTestRepo("sha1");
	fixture.put("file", "text\n");
	fixture.commit("Root");
	auto tree = fixture.git("rev-parse", "HEAD^{tree}");
	auto hash = fixture.rawCommit(tree, "", "  indented\n second  \n\nbody");
	fixture.put(".mailmap", "New Author <new@x> A <a@x>\n");
	auto mapped = fixture.view(hash);
	assert(mapped.subject == "  indented  second");
	assert(mapped.author.name == "New Author" && mapped.author.email == "new@x");
	fixture.git("config", "log.mailmap", "false");
	auto raw = fixture.view(hash);
	assert(raw.author.name == "A" && raw.author.email == "a@x");
	auto query = fixture.fileQuery(hash, "file");
	fixture.git("config", "log.mailmap", "invalid");
	auto invalid = collectException(fixture.view(hash));
	assert(invalid && invalid.msg.canFind("git could not read log.mailmap as a boolean"));
	auto invalidDiff = collectException(readGitFileDiff(fixture.gitPath, query));
	assert(invalidDiff && invalidDiff.msg.canFind("git could not read log.mailmap as a boolean"));
}

unittest // Fresh environment flags preserve the pre-exec process group.
{
	import core.sys.posix.unistd : getpgid;

	auto fixture = GitViewTestRepo("sha1");
	auto stream = new GitProcess(gitAt(fixture.gitPath, fixture.repo) ~ ["cat-file", "--batch-check"], "git cat-file failed");
	scope (exit) stream.close();
	assert(getpgid(stream.group) == stream.group);
	stream.finish();
}

unittest // Successful and timed-out textconv calls both reap descendants.
{
	import core.stdc.errno : errno, ESRCH;
	import core.sys.posix.signal : kill;
	import core.sys.posix.sys.stat : chmod;
	import std.conv : octal;
	import std.exception : assertThrown;
	import std.file : readText, remove, write;
	import std.path : buildPath;

	auto fixture = GitViewTestRepo("sha1");
	fixture.put(".gitattributes", "file diff=x\n");
	fixture.put("file", "text\0\n");
	auto hash = fixture.commit("Root");
	auto query = fixture.fileQuery(hash, "file");
	auto helper = buildPath(fixture.root, "textconv");
	auto pidFile = buildPath(fixture.root, "child");
	auto startChild = "#!/bin/sh\nsleep 60 </dev/null >/dev/null &\nprintf '%s\\n' $! > '" ~ pidFile ~ "'\n";
	write(helper, startChild ~ "printf 'converted\\n'\n");
	assert(chmod((helper ~ "\0").ptr, octal!755) == 0);
	fixture.git("config", "diff.x.textconv", helper);
	assert(readGitFileDiff(fixture.gitPath, query).hunks[0].lines == ["+converted"]);
	assert(kill(pidFile.readText.strip.to!int, 0) == -1 && errno == ESRCH);

	remove(pidFile);
	write(helper, startChild ~ "wait\n");
	assertThrown!GitTimeout(readGitFileDiff(fixture.gitPath, query, maxDiffBytes, 2.seconds));
	assert(kill(pidFile.readText.strip.to!int, 0) == -1 && errno == ESRCH);
}

unittest // Textconv diagnostics are drained and stay out of successful CLI output.
{
	import core.sys.posix.sys.stat : chmod;
	import std.conv : octal;
	import std.file : write;
	import std.path : buildPath;
	import cydo.foundation.testing : externalTestsEnabled, requiredPin;

	if (!externalTestsEnabled("real CLI textconv diagnostics")) return;
	auto fixture = GitViewTestRepo("sha1");
	fixture.put(".gitattributes", "file diff=x\n");
	fixture.put("file", "text\0\n");
	auto hash = fixture.commit("Root");
	auto query = fixture.fileQuery(hash, "file");
	auto helper = buildPath(fixture.root, "textconv");
	enum flood = "#!/bin/sh\ni=0\nwhile [ $i -lt 5000 ]; do\n"
		~ "  printf 'diagnostic line longer than the limit after repetition\\n' >&2\n"
		~ "  i=$((i + 1))\ndone\n";
	write(helper, flood ~ "printf 'converted\\n'\n");
	assert(chmod((helper ~ "\0").ptr, octal!755) == 0);
	fixture.git("config", "diff.x.textconv", helper);
	auto cli = requiredPin("CYDO_TEST_CYDO_BIN");
	auto argv = [cli, "read-git-diff", "--", query.repository, hash, query.path,
		query.oldMode, query.newMode, query.oldOid, query.newOid];
	auto success = execute(argv);
	assert(success.status == 0 && success.output.length < maxGitDiagnostics);
	assert(jsonParse!GitFileDiff(success.output).hunks[0].lines == ["+converted"]);
	write(helper, flood ~ "printf 'final diagnostic\\n' >&2\nexit 1\n");
	auto failed = execute(argv);
	assert(failed.status != 0 && failed.output.length < maxGitDiagnostics + 4096);
	assert(failed.output.canFind("final diagnostic"));
}

unittest // The byte cap applies to the selected patch rather than descendant output.
{
	import std.array : replicate;
	import std.exception : collectException;
	import std.file : mkdir, remove;
	import std.path : buildPath;

	auto fixture = GitViewTestRepo("sha1");
	fixture.put("x", "short\n");
	fixture.commit("Before");
	auto x = buildPath(fixture.repo, "x");
	remove(x);
	mkdir(x);
	fixture.put("x/large", "large line\n".replicate(200_000));
	auto hash = fixture.commit("After");
	assert(fixture.diff(hash, "x").hunks[0].lines == ["-short"]);
	assert(fixture.diff(hash, "x/large").kind == GitFileDiffKind.too_large);
	auto query = fixture.fileQuery(hash, "x/large");
	query.newOid = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
	auto mismatch = collectException(readGitFileDiff(fixture.gitPath, query));
	assert(mismatch && mismatch.msg == "the commit has no change for x/large");
	query = fixture.fileQuery(hash, "x/large");
	query.newMode = "100755";
	mismatch = collectException(readGitFileDiff(fixture.gitPath, query));
	assert(mismatch && mismatch.msg == "the commit has no change for x/large");
}

unittest // The listing honors repository content settings.
{
	auto fixture = GitViewTestRepo("sha1");
	fixture.put("file", "before\n\ncontext\n");
	auto root = fixture.commit("Root");
	fixture.git("config", "log.showRoot", "false");
	assert(fixture.view(root).files.empty);
	fixture.put("file", "after\n\ncontext\n");
	auto child = fixture.commit("Child");
	fixture.git("config", "diff.context", "0");
	assert(fixture.diff(child, "file").hunks[0].lines == ["-before", "+after"]);
	fixture.git("config", "core.bigFileThreshold", "10");
	assert(fixture.view(child).files[0].binary);
	assert(fixture.diff(child, "file").kind == GitFileDiffKind.binary);
	fixture.git("config", "--unset", "log.showRoot");
	assert(fixture.diff(root, "file").kind == GitFileDiffKind.binary);
}

unittest // Each isolated row matches the whole-commit patch under Git's diff settings.
{
	import core.sys.posix.sys.stat : chmod;
	import std.array : join, replace;
	import std.conv : octal;
	import std.file : mkdir, remove, rename, rmdir, symlink, write;
	import std.path : buildPath;
	import std.range : iota;
	import std.algorithm : map;

	auto fixture = GitViewTestRepo("sha1");
	auto common = 40.iota.map!(i => "preserved line " ~ i.to!string ~ "\n").join;
	auto copyBody = common.replace("preserved", "copy candidate");
	mkdir(buildPath(fixture.repo, "dir"));
	fixture.put("dir/file", "child\n");
	fixture.put("x", "original file\n");
	fixture.put("exact", "exact rename\n");
	fixture.put("source", common);
	fixture.put("copy", copyBody ~ "copy\n");
	fixture.put("mode", "mode\n");
	fixture.put("type", "symlink target\n");
	fixture.put("gitlink", "file contents\n");
	fixture.put("text", "before\n\ncontext\n");
	fixture.put("binary", "binary\0before\n");
	fixture.put("converted", "raw\0before\n");
	fixture.put("attr", "attr before\n");
	fixture.put(".gitattributes", "converted diff=convert\nattr -diff\n");
	auto parent = fixture.commit("Before");
	remove(buildPath(fixture.repo, "x"));
	mkdir(buildPath(fixture.repo, "x"));
	rename(buildPath(fixture.repo, "exact"), buildPath(fixture.repo, "x/exact"));
	remove(buildPath(fixture.repo, "source"));
	fixture.put("renamed", common ~ "edited tail\n");
	fixture.put("copy-target", copyBody ~ "copy\n");
	fixture.put("copy", copyBody ~ "copy\nchanged\n");
	remove(buildPath(fixture.repo, "dir/file"));
	rmdir(buildPath(fixture.repo, "dir"));
	fixture.put("dir", "file\n");
	remove(buildPath(fixture.repo, "type"));
	symlink("text", buildPath(fixture.repo, "type"));
	assert(chmod((buildPath(fixture.repo, "mode") ~ "\0").ptr, octal!755) == 0);
	assert(chmod((buildPath(fixture.repo, "renamed") ~ "\0").ptr, octal!755) == 0);
	fixture.put("text", "after\n\ncontext\n");
	fixture.put("binary", "binary\0after\n");
	fixture.put("converted", "raw\0after\n");
	fixture.put("attr", "attr after\n");
	fixture.put("empty", "");
	fixture.git("add", "-A");
	fixture.git("update-index", "--cacheinfo", "160000," ~ parent ~ ",gitlink");
	fixture.git("commit", "-m", "After");
	auto commit = fixture.git("rev-parse", "HEAD");
	// The helper is deliberately content-sensitive so equal conversion cannot hide a bad patch.
	auto helper = buildPath(fixture.root, "convert");
	write(helper, "#!/bin/sh\nIFS= read -r value < \"$1\"\nprintf '%s\\n' \"$value\"\n");
	assert(chmod((helper ~ "\0").ptr, octal!755) == 0);
	fixture.git("config", "diff.convert.textconv", helper);

	void compare()
	{
		auto configured = fixture.git("show", "-z", "--raw", "--numstat", "--format=", "--no-abbrev", commit);
		assert(fixture.view(commit).files == parseDiffTreeListing(configured));

		auto raw = fixture.git("show", "-z", "--raw", "--numstat", "--format=", "--no-abbrev",
			"-O/dev/null", commit);
		auto rows = parseDiffTreeListing(raw);
		auto whole = fixture.git("show", "-p", "--full-index", "-O/dev/null", "--format=", commit) ~ "\n";
		string[] oracleLines;
		foreach (line; whole.split('\n'))
			if (!line.startsWith("similarity index ") && !line.startsWith("rename from ")
				&& !line.startsWith("rename to ") && !line.startsWith("copy from ") && !line.startsWith("copy to "))
				oracleLines ~= line;
		auto stream = new GitProcess(oracleLines.join("\n"));
		size_t budget = maxDiffBytes;
		foreach (row; rows)
		{
			auto query = GitCommitFileQuery(fixture.repo, commit, row.path, row.old_mode, row.new_mode,
				row.old_oid, row.new_oid, row.old_path);
			GitDiffHunk[] expected;
			bool binary;
			if (row.old_path !is null && row.old_oid == row.new_oid && row.old_mode == row.new_mode)
			{
				auto header = stream.token('\n', budget);
				assert(header == sectionHeader ~ "a/" ~ row.old_path ~ " b/" ~ row.path);
			}
			else
				foreach (pair; expectedSections(query))
					readSection(stream, budget, pair, row.path, row.old_path is null ? row.path : row.old_path,
						expected, binary);
			auto patch = readGitFileDiff(fixture.gitPath, query);
			assert(patch.hunks == expected, row.path);
			assert(patch.kind == (binary ? GitFileDiffKind.binary : expected.length
				? GitFileDiffKind.text : GitFileDiffKind.no_content_change), row.path);
		}
		assert(stream.done());
	}
	compare();
	auto order = buildPath(fixture.root, "order");
	write(order, "dir/file\ndir\n");
	foreach (config; [["diff.renames", "copies"], ["diff.renames", "false"],
		["diff.algorithm", "patience"], ["diff.context", "1"], ["diff.orderFile", order]])
	{
		fixture.git("config", config[0], config[1]);
		compare();
		if (config[0] == "diff.orderFile")
		{
			auto rows = fixture.view(commit).files;
			assert(rows[0].path == "dir/file" && rows[1].path == "dir");
			assert(fixture.diff(commit, "dir").hunks[0].lines == ["+file"]);
		}
		fixture.git("config", "--unset", config[0]);
	}
	auto converted = fixture.fileQuery(commit, "converted");
	assert(readGitFileDiff(fixture.gitPath, converted).kind == GitFileDiffKind.text);
	assert(fixture.diff(commit, "attr").kind == GitFileDiffKind.binary);
	write(buildPath(fixture.repo, ".git", "info", "attributes"), "renamed -diff\ntext -diff\n");
	assert(fixture.diff(commit, "renamed", "source").kind == GitFileDiffKind.binary);
	assert(fixture.diff(commit, "text").kind == GitFileDiffKind.binary);
}

unittest // An isolated patch never lazily fetches a missing promisor blob.
{
	import std.exception : collectException;
	import std.path : buildPath;

	auto fixture = GitViewTestRepo("sha1");
	fixture.put("file", "content\n");
	auto hash = fixture.commit("Root");
	auto query = fixture.fileQuery(hash, "file");
	fixture.git("config", "uploadpack.allowFilter", "true");
	fixture.git("config", "uploadpack.allowAnySHA1InWant", "true");
	auto clone = buildPath(fixture.root, "partial");
	fixture.git("clone", "--no-checkout", "--filter=blob:none", "file://" ~ fixture.repo, clone);
	fixture.git("-C", clone, "config", "protocol.file.allow", "always");
	auto before = fixture.git("-C", clone, "count-objects", "-v");
	query.repository = clone;
	auto view = collectException(readGitCommitView(fixture.gitPath, hash, [clone]));
	assert(view && view.msg.canFind("git could not list commit changes"));
	assert(collectException(readGitFileDiff(fixture.gitPath, query)));
	assert(fixture.git("-C", clone, "count-objects", "-v") == before);
}

unittest // Gitlink transitions select the exact path, and identical pairs need no patch process.
{
	import core.sys.posix.sys.stat : chmod;
	import std.conv : octal;
	import std.file : exists, mkdir, remove, rmdir, write;
	import std.path : buildPath;

	auto fixture = GitViewTestRepo("sha1");
	fixture.put("base", "base\n");
	auto base = fixture.commit("Root");
	fixture.git("update-index", "--add", "--cacheinfo", "160000," ~ base ~ ",x");
	fixture.git("commit", "-m", "Gitlink");
	auto x = buildPath(fixture.repo, "x");
	mkdir(x);
	fixture.put("x/y", "child\n");
	fixture.git("update-index", "--force-remove", "x");
	auto directory = fixture.commit("Directory");
	assert(fixture.diff(directory, "x").hunks[0].lines == ["-Subproject commit " ~ base]);
	assert(fixture.diff(directory, "x/y").hunks[0].lines == ["+child"]);
	remove(buildPath(x, "y"));
	rmdir(x);
	fixture.git("update-index", "--force-remove", "x/y");
	fixture.git("update-index", "--add", "--cacheinfo", "160000," ~ base ~ ",x");
	fixture.git("commit", "-m", "Gitlink again");
	auto gitlink = fixture.git("rev-parse", "HEAD");
	assert(fixture.diff(gitlink, "x").hunks[0].lines == ["+Subproject commit " ~ base]);
	assert(fixture.diff(gitlink, "x/y").hunks[0].lines == ["-child"]);

	fixture.git("update-index", "--force-remove", "x");
	fixture.git("update-index", "--add", "--cacheinfo", "160000," ~ base ~ ",moved");
	fixture.git("commit", "-m", "Move gitlink");
	auto move = fixture.git("rev-parse", "HEAD");
	auto query = fixture.fileQuery(move, "moved", "x");
	auto wrapper = buildPath(fixture.root, "git");
	auto marker = buildPath(fixture.root, "patch-started");
	write(wrapper, "#!/bin/sh\nfor arg do\n"
		~ "  case \"$arg\" in show|diff) : > '" ~ marker ~ "';; esac\ndone\n"
		~ "exec '" ~ fixture.gitPath ~ "' \"$@\"\n");
	assert(chmod((wrapper ~ "\0").ptr, octal!755) == 0);
	assert(readGitFileDiff(wrapper, query).kind == GitFileDiffKind.no_content_change);
	assert(!exists(marker));
	fixture.git("config", "diff.ignoreSubmodules", "all");
	assert(fixture.view(move).files.empty);
}

version (unittest) private string[] writeGitTestCollision(ref GitViewTestRepo fixture,
	string[] shapes, scope string delegate(string, size_t) payload)
{
	import std.algorithm : all;
	import std.digest.sha : sha1Of;
	import std.digest : toHexString;

	auto types = shapes.dup;
	foreach (ref type; types)
		if (type == "commit-tag")
			type = "tag";
	auto byPrefix = new string[string][](types.length);
	foreach (round; 0 .. 10_000)
		foreach (slot, type; types)
		{
			auto bytes = payload(shapes[slot], round * types.length + slot);
			auto oid = sha1Of(type ~ " " ~ bytes.length.to!string ~ "\0" ~ bytes).toHexString;
			auto prefix = oid[0 .. 4].idup.toLower;
			byPrefix[slot][prefix] = bytes;
			if (byPrefix.all!(candidates => prefix in candidates))
			{
				string[] oids;
				foreach (i, kind; types)
					oids ~= fixture.object(kind, byPrefix[i][prefix]);
				return oids;
			}
		}
	assert(0, "No four-digit SHA-1 collision found");
}

version (unittest) private string shadowGitTestCommitCollision(ref GitViewTestRepo fixture)
{
	auto tree = fixture.object("tree", "");
	auto commits = writeGitTestCollision(fixture, ["commit", "commit"], (type, nonce) =>
		"tree " ~ tree ~ "\nauthor A <a@b> 1700000000 +0000\n"
		~ "committer A <a@b> 1700000000 +0000\n\ncommit " ~ nonce.to!string ~ "\n");
	auto prefix = commits[0][0 .. 4];
	assert(commits[0] != commits[1] && commits[1].startsWith(prefix));
	fixture.git("update-ref", "refs/heads/" ~ prefix, commits[1]);
	return prefix;
}

unittest // A hash-shaped branch cannot hide a card's two-commit ambiguity.
{
	import std.exception : collectException;

	auto fixture = GitViewTestRepo("sha1");
	auto prefix = shadowGitTestCommitCollision(fixture);
	auto failure = collectException(fixture.view(prefix));
	assert(failure && failure.msg.canFind(prefix ~ " is ambiguous"));
}

unittest // Every matching ref spelling leaves a unique object prefix resolvable.
{
	foreach (spelling; ["refs/heads/", "refs/tags/", "refs/", "refs/remotes/", ""])
	{
		auto fixture = GitViewTestRepo("sha1");
		fixture.put("file", "original\n");
		auto original = fixture.commit("Original");
		fixture.put("file", "target\n");
		auto target = fixture.commit("Ref target");
		auto prefix = original[0 .. 12];
		auto refName = spelling ~ prefix;
		if (spelling.empty)
			fixture.put(".git/" ~ prefix, target ~ "\n");
		else
			fixture.git("update-ref", refName ~ (spelling == "refs/remotes/" ? "/HEAD" : ""), target);
		assert(fixture.view(prefix).hash == original, "Ref spelling shadowed object: " ~ refName);
	}
}

unittest // Ref-free collision hints agree with Git before and after adding a branch.
{
	import std.exception : collectException;

	foreach (shape; [["commit", "blob"], ["commit", "commit"], ["tree", "blob"], ["tag", "blob"],
		["tag", "commit"], ["blob", "blob", "commit"], ["tree", "commit"], ["tag", "tree"],
		["commit-tag", "blob"]])
	{
		auto fixture = GitViewTestRepo("sha1");
		auto tree = fixture.object("tree", "");
		auto branchTarget = fixture.rawCommit(tree, "", "Branch target\n");
		auto blob = fixture.object("blob", "Tree entry\n");
		char[20] bytes;
		foreach (i, ref value; bytes)
			value = cast(char) blob[2 * i .. 2 * i + 2].to!ubyte(16);
		auto blobBytes = bytes[].idup;
		auto oids = writeGitTestCollision(fixture, shape, (type, nonce) {
			auto suffix = nonce.to!string;
			switch (type)
			{
				case "blob": return "blob " ~ suffix ~ "\n";
				case "tree": return "100644 f" ~ suffix ~ "\0" ~ blobBytes;
				case "commit": return "tree " ~ tree ~ "\nauthor A <a@x> 1700000000 +0000\n"
					~ "committer A <a@x> 1700000000 +0000\n\ncommit " ~ suffix ~ "\n";
				case "tag": return "object " ~ tree ~ "\ntype tree\ntag t" ~ suffix
					~ "\ntagger A <a@x> 1700000000 +0000\n\ntag\n";
				case "commit-tag": return "object " ~ branchTarget ~ "\ntype commit\ntag t" ~ suffix
					~ "\ntagger A <a@x> 1700000000 +0000\n\ntag\n";
				default: assert(0);
			}
		});
		auto prefix = oids[0][0 .. 4];
		assert(fixture.git("rev-parse", "--disambiguate=" ~ prefix).split.length == shape.length);

		void check(string[] reply, string hint)
		{
			auto context = shape.to!string ~ " with core.disambiguate=" ~ hint;
			GitCommitView view;
			auto failure = collectException(view = fixture.view(prefix));
			switch (reply[1])
			{
				case "commit": assert(failure is null && view.hash == reply[0], context); break;
				case "ambiguous": assert(failure && failure.msg.canFind(prefix ~ " is ambiguous"), context); break;
				case "blob":
				case "tree":
				case "tag":
					assert(failure && failure.msg.canFind(prefix ~ " is a " ~ reply[1]), context);
					break;
				default: assert(0, "Unexpected Git oracle reply: " ~ reply.to!string);
			}
		}

		enum hints = ["none", "commit", "committish", "tree", "treeish", "blob", "COMMIT"];
		string[][] replies;
		foreach (hint; hints)
		{
			fixture.git("config", "core.disambiguate", hint);
			auto oracle = pipeProcess([fixture.gitPath, "-C", fixture.repo, "cat-file", "--batch-check"],
				Redirect.stdin | Redirect.stdout | Redirect.stderr, hardenedGitEnvironment(), Config.newEnv);
			oracle.stdin.writeln(prefix);
			oracle.stdin.close();
			auto reply = oracle.stdout.readln().split;
			auto diagnostic = oracle.stderr.readln();
			assert(wait(oracle.pid) == 0, diagnostic);
			assert(reply.length >= 2, diagnostic);
			replies ~= reply;
			check(reply, hint);
		}
		fixture.git("update-ref", "refs/heads/" ~ prefix, branchTarget);
		foreach (i, hint; hints)
		{
			fixture.git("config", "core.disambiguate", hint);
			check(replies[i], hint);
		}
	}
}

unittest // A hash-shaped branch cannot redirect a full object ID.
{
	auto fixture = GitViewTestRepo("sha1");
	fixture.put("file", "original\n");
	auto original = fixture.commit("Original");
	fixture.put("file", "target\n");
	auto target = fixture.commit("Ref target");
	fixture.git("update-ref", "refs/heads/" ~ original, target);
	assert(fixture.view(original).hash == original);
}

unittest // Git's core.disambiguate setting applies to abbreviated objects.
{
	import std.digest.sha : sha1Of;
	import std.digest : toHexString;
	import std.string : toLower;

	auto fixture = GitViewTestRepo("sha1");
	fixture.put("file", "data\n");
	auto commit = fixture.commit("Commit");
	auto prefix = commit[0 .. 4];
	string blob;
	for (size_t i; ; ++i)
	{
		auto text = "collision " ~ i.to!string;
		if (sha1Of("blob " ~ text.length.to!string ~ "\0" ~ text).toHexString.toLower.startsWith(prefix))
		{
			blob = fixture.object("blob", text);
			break;
		}
	}
	assert(blob.startsWith(prefix));
	{
		auto objects = new RepositoryObjects(fixture.gitPath, fixture.repo);
		scope (exit) objects.close();
		assert(objects.resolve([prefix])[prefix].kind == ResolutionKind.ambiguous);
		objects.finish();
	}
	fixture.git("config", "core.disambiguate", "commit");
	assert(fixture.view(prefix).hash == commit);
}

unittest // Textconv runs while other configured helpers stay inactive.
{
	import core.sys.posix.sys.stat : chmod;
	import std.conv : octal;
	import std.exception : collectException;
	import std.file : exists, mkdir, write;
	import std.path : buildPath;
	import cydo.foundation.testing : ScopedEnv;
	import cydo.protocol : GitCommitReference;

	auto fixture = GitViewTestRepo("sha1");
	fixture.put(".gitattributes", "* diff=x\n");
	fixture.put("file", "content\n");
	fixture.commit("Root");
	auto tree = fixture.git("rev-parse", "HEAD^{tree}");
	auto hash = fixture.rawCommit(tree, "gpgsig -----BEGIN PGP SIGNATURE-----\n"
		~ " fixture\n -----END PGP SIGNATURE-----\n", "Signed-looking fixture\n");

	auto marker = buildPath(fixture.root, "helper-ran");
	auto pathEnv = ScopedEnv(["PATH": fixture.root ~ ":" ~ environment.get("PATH", "")]);
	auto hooks = buildPath(fixture.root, "hooks");
	mkdir(hooks);
	auto helper = buildPath(hooks, "post-index-change");
	write(helper, "#!/bin/sh\n: > '" ~ marker ~ "'\n");
	assert(chmod((helper ~ "\0").ptr, octal!755) == 0);
	auto falseHook = buildPath(fixture.root, "false");
	write(falseHook, "#!/bin/sh\n: > '" ~ marker ~ "'\n");
	assert(chmod((falseHook ~ "\0").ptr, octal!755) == 0);
	foreach (key; ["core.fsmonitor", "diff.external", "diff.x.command", "core.pager", "gpg.program"])
		fixture.git("config", key, helper);
	fixture.git("config", "core.hooksPath", hooks);
	fixture.git("config", "log.showSignature", "true");
	fixture.git("config", "core.repositoryformatversion", "1");
	fixture.git("config", "extensions.partialClone", "origin");
	fixture.git("config", "remote.origin.promisor", "true");
	fixture.git("config", "remote.origin.url", "ext::" ~ helper);

	assert(fixture.view(hash).subject == "Signed-looking fixture");
	auto converted = buildPath(fixture.root, "converted");
	auto textconv = buildPath(fixture.root, "textconv");
	write(textconv, "#!/bin/sh\n: > '" ~ converted ~ "'\nprintf 'converted\\n'\n");
	assert(chmod((textconv ~ "\0").ptr, octal!755) == 0);
	fixture.git("config", "diff.x.textconv", textconv);
	assert(fixture.diff(hash, "file").hunks == [GitDiffHunk(0, 0, 1, 1, ["+converted"])]);
	assert(exists(converted));
	auto missing = collectException(fixture.view("0123456789abcdef0123456789abcdef01234567"));
	assert(missing && missing.msg.canFind("unknown object"));
	auto subjects = readGitSubjects(fixture.gitPath, buildSubjectsCommand(
		GitCommitSubjectsRequest([GitCommitReference(hash, [fixture.repo])])));
	assert(subjects.results == [
		GitCommitSubject(GitReferenceStatus.resolved, fixture.repo, hash, "Signed-looking fixture"),
	]);
	assert(!exists(marker), "Repository-configured Git helper ran");
}

unittest // Subject batches preserve reference order and report each lookup outcome.
{
	import std.array : replicate;
	import std.path : buildPath;
	import cydo.protocol : GitCommitReference;

	auto fixture = GitViewTestRepo("sha1");
	fixture.put("file", "content\n");
	auto hash = fixture.commit("First subject");
	auto empty = fixture.rawCommit(fixture.git("rev-parse", "HEAD^{tree}"), "", "");
	auto blob = fixture.object("blob", "cydo collision 6028");
	auto collision = fixture.object("blob", "cydo collision 9752");
	assert(blob != collision && blob[0 .. 7] == collision[0 .. 7]);
	auto missingRepo = buildPath(fixture.root, "missing");
	auto sha256 = GitViewTestRepo("sha256");
	sha256.put("file", "content\n");
	auto unsupported = sha256.commit("SHA-256 subject");
	auto huge = fixture.rawCommit(fixture.git("rev-parse", "HEAD^{tree}"), "",
		"x".replicate(maxCommitObjectBytes + 1));

	auto request = GitCommitSubjectsRequest([
		GitCommitReference(hash[0 .. 12], [missingRepo, fixture.repo]),
		GitCommitReference("0".replicate(40), [missingRepo, fixture.repo]),
		GitCommitReference(blob[0 .. 7], [fixture.repo]),
		GitCommitReference(blob, [fixture.repo]),
		GitCommitReference(unsupported, [sha256.repo]),
		GitCommitReference(huge, [fixture.repo]),
		GitCommitReference(empty, [fixture.repo]),
	]);
	auto results = readGitSubjects(fixture.gitPath, buildSubjectsCommand(request)).results;
	alias Status = GitReferenceStatus;
	assert(results.length == request.references.length);
	assert(results[0] == GitCommitSubject(Status.resolved, fixture.repo, hash, "First subject"));
	assert(results[1].status == Status.not_found);
	assert(results[1].reason.canFind(missingRepo ~ ": "));
	assert(results[1].reason.canFind(fixture.repo ~ ": unknown object"));
	assert(results[2].status == Status.ambiguous && results[2].reason.canFind("ambiguous"));
	assert(results[3].status == Status.not_a_commit && results[3].reason.canFind("is a blob"));
	assert(results[4].status == Status.not_found);
	assert(results[4].reason.canFind(sha256.repo ~ ": SHA-256 repositories are not supported"));
	assert(results[5].status == Status.too_large);
	assert(results[6] == GitCommitSubject(Status.resolved, fixture.repo, empty, ""));
}

unittest // A hash-shaped branch cannot hide a batch's two-commit ambiguity.
{
	import cydo.protocol : GitCommitReference;

	auto fixture = GitViewTestRepo("sha1");
	auto prefix = shadowGitTestCommitCollision(fixture);
	auto request = GitCommitSubjectsRequest([GitCommitReference(prefix, [fixture.repo])]);
	auto results = readGitSubjects(fixture.gitPath, buildSubjectsCommand(request)).results;
	assert(results.length == 1 && results[0].status == GitReferenceStatus.ambiguous);
}

unittest // The batch reuses each repository's cat-file process.
{
	import core.sys.posix.sys.stat : chmod;
	import std.algorithm : sort;
	import std.conv : octal;
	import std.file : readText, write;
	import std.path : buildPath;
	import std.string : splitLines;
	import cydo.protocol : GitCommitReference;

	auto first = GitViewTestRepo("sha1");
	auto second = GitViewTestRepo("sha1");
	first.put("file", "one\n");
	second.put("file", "two\n");
	auto firstHash = first.commit("First");
	auto secondHash = second.commit("Second");
	auto wrapper = buildPath(first.root, "git");
	auto count = buildPath(first.root, "git-process-count");
	write(wrapper, "#!/bin/sh\n"
		~ "for arg do\n"
		~ "  if [ \"$previous\" = -C ]; then repo=$arg; fi\n"
		~ "  case \"$arg\" in\n"
		~ "    cat-file|log|core.disambiguate) operation=$arg ;;\n"
		~ "    --disambiguate=*) operation=disambiguate ;;\n"
		~ "  esac\n"
		~ "  previous=$arg\n"
		~ "done\n"
		~ "if [ -n \"$operation\" ]; then printf '%s %s\\n' \"$operation\" \"$repo\" >> '" ~ count ~ "'; fi\n"
		~ "exec '" ~ first.gitPath ~ "' \"$@\"\n");
	assert(chmod((wrapper ~ "\0").ptr, octal!755) == 0);

	GitCommitSubjectsRequest request;
	foreach (i; 0 .. 5)
	{
		request.references ~= GitCommitReference(firstHash[0 .. 12 + i], [first.repo, second.repo]);
		request.references ~= GitCommitReference(secondHash[0 .. 12 + i], [first.repo, second.repo]);
	}
	auto results = readGitSubjects(wrapper, buildSubjectsCommand(request)).results;
	assert(results.length == 10);
	foreach (i, result; results)
		assert(result == (i % 2 == 0
			? GitCommitSubject(GitReferenceStatus.resolved, first.repo, firstHash, "First")
			: GitCommitSubject(GitReferenceStatus.resolved, second.repo, secondHash, "Second")));
	auto invocations = count.readText.splitLines;
	auto expected = ["cat-file " ~ first.repo, "cat-file " ~ second.repo,
		"disambiguate " ~ first.repo, "disambiguate " ~ second.repo,
		"log " ~ first.repo, "log " ~ second.repo];
	assert(invocations.sort.release == expected.sort.release);
}

unittest // Batch limits and malformed references are rejected before a sandbox launch.
{
	import std.array : replicate;
	import std.exception : assertThrown;
	import cydo.protocol : GitCommitReference;

	auto valid = GitCommitReference("abcd", ["/b", "/a"]);
	auto request = GitCommitSubjectsRequest([valid, GitCommitReference("deadbeef", ["/a", "/c", "/b"])]);
	auto command = buildSubjectsCommand(request);
	assert(command.repositories == ["/b", "/a", "/c"]);
	assert(command.references == [
		GitSubjectsCommandReference("abcd", [0, 1]),
		GitSubjectsCommandReference("deadbeef", [1, 2, 0]),
	]);
	assertThrown(buildSubjectsCommand(GitCommitSubjectsRequest()));
	assertThrown(buildSubjectsCommand(GitCommitSubjectsRequest([valid].replicate(65))));
	assertThrown(buildSubjectsCommand(GitCommitSubjectsRequest([
		GitCommitReference("abcd", ["/repo"].replicate(9)),
	])));
	GitCommitReference[] distinct;
	foreach (i; 0 .. 17)
		distinct ~= GitCommitReference("abcd", ["/repo" ~ i.to!string]);
	assertThrown(buildSubjectsCommand(GitCommitSubjectsRequest(distinct)));
	foreach (bad; [GitCommitReference("abcd", ["relative"]), GitCommitReference("abcg", ["/repo"]),
		GitCommitReference("a".replicate(41), ["/repo"]), GitCommitReference("a".replicate(63), ["/repo"])])
		assertThrown(buildSubjectsCommand(GitCommitSubjectsRequest([bad])));
	assertThrown(readGitCommitSubjects(
		delegate Promise!SandboxedCommandResult(int tid, string[] args) {
			assert(0, "NUL repository reached the runner");
		},
		17, GitCommitSubjectsRequest([GitCommitReference("abcd", ["/with\0nul"])])));
}

unittest // The sandbox receives indexed references and must return one result per reference.
{
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : GitCommitReference;

	auto response = new Promise!SandboxedCommandResult;
	auto read = readGitCommitSubjects((int tid, string[] args) {
		assert(tid == 17);
		assert(args.length == 6 && args[0 .. 3] == [cydoBinaryPath, "read-git-subjects", "--"]);
		assert(args[4 .. $] == ["/second repo", "/first"]);
		assert(jsonParse!(GitSubjectsCommandReference[])(args[3]) == [
			GitSubjectsCommandReference("abcd", [0, 1]),
			GitSubjectsCommandReference("1234", [1]),
		]);
		return response;
	}, 17, GitCommitSubjectsRequest([
		GitCommitReference("abcd", ["/second repo", "/first"]),
		GitCommitReference("1234", ["/first"]),
	]));
	string reason;
	read.then((immutable(ubyte)[] result) { assert(0, "Accepted a partial batch"); },
		(Exception e) { reason = e.msg; }).ignoreResult();
	response.fulfill(SandboxedCommandResult(0,
		cast(immutable(ubyte)[]) `{"results":[{"status":"not_found"}]}`));
	drainNextTicks();
	assert(reason.canFind("results do not match the reference count"), reason);
}

unittest // A rejected commit can resolve in the next repository while its neighbors stay readable.
{
	import cydo.protocol : GitCommitReference;

	auto fixture = GitViewTestRepo("sha1");
	auto later = GitViewTestRepo("sha1");
	auto sha256 = GitViewTestRepo("sha256");
	fixture.put("file", "data\n");
	auto first = fixture.commit("First");
	fixture.put("file", "more data\n");
	fixture.commit("Last");
	auto tree = fixture.git("rev-parse", "HEAD^{tree}");
	enum corrupt = "author A <a@x> 1112911993 +0200\ncommitter C <c@x> 1112911993 +0200\n\nno tree";
	auto malformed = fixture.object("commit", corrupt);
	assert(later.object("commit", corrupt) == malformed);
	later.put("file", "valid\n");
	auto replacement = later.commit("Readable replacement");
	later.git("replace", malformed, replacement);
	assert(later.view(malformed).subject == "Readable replacement");
	auto last = fixture.rawCommit(tree, "", "  indented\n second  \n\nbody");
	auto command = buildSubjectsCommand(GitCommitSubjectsRequest([
		GitCommitReference(first[0 .. 12], [sha256.repo, fixture.repo]),
		GitCommitReference(malformed, [fixture.repo, later.repo]),
		GitCommitReference(last, [fixture.repo]),
		GitCommitReference(first[0 .. 12], [sha256.repo]),
	]));
	auto subjects = readGitSubjects(fixture.gitPath, command).results;
	assert(subjects[0] == GitCommitSubject(GitReferenceStatus.resolved, fixture.repo, first, "First"));
	assert(subjects[1] == GitCommitSubject(GitReferenceStatus.resolved, later.repo, malformed, "Readable replacement"));
	assert(subjects[2] == GitCommitSubject(GitReferenceStatus.resolved, fixture.repo, last, "  indented  second"));
	assert(subjects[3] == GitCommitSubject(GitReferenceStatus.not_found,
		reason: sha256.repo ~ ": " ~ unsupportedFormat));
}

unittest // Batch subjects use Git's encoding and ignore notes and pretty aliases.
{
	import cydo.protocol : GitCommitReference;

	auto fixture = GitViewTestRepo("sha1");
	fixture.put("file", "text\n");
	fixture.commit("Root");
	auto tree = fixture.git("rev-parse", "HEAD^{tree}");
	auto oid = fixture.rawCommit(tree, "encoding ISO-8859-1\n", "  caf\xE9\n second  \n\nbody");
	auto command = buildSubjectsCommand(GitCommitSubjectsRequest([GitCommitReference(oid, [fixture.repo])]));
	auto expected = [GitCommitSubject(GitReferenceStatus.resolved, fixture.repo, oid, "  caf\u00e9  second")];
	assert(readGitSubjects(fixture.gitPath, command).results == expected);
	fixture.git("notes", "add", "-m", "Note", oid);
	fixture.git("config", "notes.displayRef", "refs/notes/*");
	fixture.git("config", "format.pretty", "nosuchalias");
	fixture.git("config", "log.showSignature", "true");
	fixture.git("config", "i18n.logOutputEncoding", "ISO-8859-1");
	assert(readGitSubjects(fixture.gitPath, command).results == expected);
}

unittest // Batch repository failures preserve their reason and continue the walk.
{
	import cydo.protocol : GitCommitReference;
	auto first = GitViewTestRepo("sha1");
	auto second = GitViewTestRepo("sha1");
	first.put("file", "same\n");
	second.put("file", "same\n");
	auto oid = first.commit("Same");
	assert(oid == second.commit("Same"));
	first.git("config", "log.mailmap", "invalid");
	auto results = readGitSubjects(first.gitPath, buildSubjectsCommand(GitCommitSubjectsRequest([
		GitCommitReference(oid, [first.repo]), GitCommitReference(oid, [first.repo, second.repo]),
	]))).results;
	assert(results[0].status == GitReferenceStatus.not_found);
	assert(results[0].reason.startsWith(first.repo ~ ": git could not read log.mailmap as a boolean"));
	assert(results[1] == GitCommitSubject(GitReferenceStatus.resolved, second.repo, oid, "Same"));
}

unittest // Framing failure and output overflow are whole-call failures.
{
	import core.sys.posix.sys.stat : chmod;
	import std.conv : octal;
	import std.exception : collectException;
	import std.file : write;
	import std.path : buildPath;
	import cydo.protocol : GitCommitReference;

	auto fixture = GitViewTestRepo("sha1");
	fixture.put("file", "data\n");
	auto oid = fixture.commit("Valid");
	auto command = buildSubjectsCommand(GitCommitSubjectsRequest([GitCommitReference(oid, [fixture.repo])]));
	auto wrapper = buildPath(fixture.root, "git");
	foreach (operation, reason; [
		"printf 'invalid\\000'": "unexpected git log object ID",
		"i=0; while [ $i -lt 100000 ]; do printf '%064d' 0; i=$((i + 1)); done": "git output exceeds its byte limit",
	])
	{
		write(wrapper, "#!/bin/sh\nfor arg do\n"
			~ "  if [ \"$arg\" = log ]; then\n"
			~ "    while IFS= read -r oid; do :; done\n    " ~ operation ~ "\n    exit\n  fi\ndone\n"
			~ "exec '" ~ fixture.gitPath ~ "' \"$@\"\n");
		assert(chmod((wrapper ~ "\0").ptr, octal!755) == 0);
		auto failure = collectException(readGitSubjects(wrapper, command));
		assert(failure && failure.msg.canFind(reason), failure ? failure.msg : reason);
	}
}

unittest // Late formatter failures return to each reference's ordered repository walk.
{
	import cydo.protocol : GitCommitReference;
	import std.path : buildPath;

	auto first = GitViewTestRepo("sha1");
	auto second = GitViewTestRepo("sha1");
	second.put("file", "content\n");
	second.commit("Seed");
	auto tree = second.git("rev-parse", "HEAD^{tree}");
	auto oid = first.rawCommit(tree, "", "Same commit\n");
	assert(second.rawCommit(tree, "", "Same commit\n") == oid);
	assert(first.git("cat-file", "commit", oid).startsWith("tree " ~ tree));
	auto request = buildSubjectsCommand(GitCommitSubjectsRequest([
		GitCommitReference(oid, [first.repo, second.repo]),
	]));
	foreach (setting; ["diff.algorithm", "log.showRoot"])
	{
		first.git("config", setting, "invalid");
		auto results = readGitSubjects(first.gitPath, request).results;
		assert(results == [GitCommitSubject(GitReferenceStatus.resolved, second.repo, oid, "Same commit")]);
		second.git("config", setting, "invalid");
		auto failures = readGitSubjects(first.gitPath, request).results;
		assert(failures[0].status == GitReferenceStatus.not_found);
		assert(failures[0].reason.startsWith(first.repo ~ ": git cannot format commit log"));
		assert(failures[0].reason.canFind("\n" ~ second.repo ~ ": git cannot format commit log"));
		first.git("config", "--unset", setting);
		second.git("config", "--unset", setting);
	}
	first.git("config", "diff.orderFile", buildPath(first.root, "missing-order"));
	assert(readGitSubjects(first.gitPath, request).results
		== [GitCommitSubject(GitReferenceStatus.resolved, first.repo, oid, "Same commit")]);
}

unittest // The internal CLI survives a Git reader that closes stdin before the next request.
{
	import core.sys.posix.signal : SIG_DFL, SIGPIPE, sigaction, sigaction_t, sigemptyset;
	import core.sys.posix.sys.stat : chmod;
	import std.conv : octal;
	import std.file : write;
	import std.path : buildPath;
	import cydo.protocol : GitCommitReference;
	import cydo.foundation.testing : externalTestsEnabled, requiredPin;

	if (!externalTestsEnabled("real CLI Git reader SIGPIPE")) return;
	auto first = GitViewTestRepo("sha1");
	auto second = GitViewTestRepo("sha1");
	first.put("file", "same\n");
	second.put("file", "same\n");
	auto oid = first.commit("Same");
	assert(second.commit("Same") == oid);
	first.put("file", "new\n");
	second.put("file", "new\n");
	auto next = first.commit("Next");
	assert(second.commit("Next") == next);

	auto wrapper = buildPath(first.root, "git");
	write(wrapper, "#!/bin/sh\nrepo=\nprevious=\nfor arg do\n"
		~ "  if [ \"$previous\" = -C ]; then repo=$arg; fi\n"
		~ "  if [ \"$arg\" = cat-file ] && [ \"$repo\" = '" ~ first.repo ~ "' ]; then\n"
		~ "    IFS= read -r oid || exit 1\n    exec 0<&-\n    printf '%s commit 10\\n' \"$oid\"\n    exit 128\n  fi\n"
		~ "  previous=$arg\ndone\nexec '" ~ first.gitPath ~ "' \"$@\"\n");
	assert(chmod((wrapper ~ "\0").ptr, octal!755) == 0);
	auto cli = requiredPin("CYDO_TEST_CYDO_BIN");
	auto request = buildSubjectsCommand(GitCommitSubjectsRequest([
		GitCommitReference(oid, [first.repo]), GitCommitReference(next, [first.repo, second.repo]),
	]));
	// The unittest runner already ignores SIGPIPE. Restore the default in
	// the child so only the internal CLI's initialization can prevent it.
	auto config = Config(preExecFunction: () @trusted {
		sigaction_t action;
		action.sa_handler = SIG_DFL;
		sigemptyset(&action.sa_mask);
		return sigaction(SIGPIPE, &action, null) == 0;
	});
	auto run = execute([cli, "read-git-subjects", "--", toJson(request.references)] ~ request.repositories,
		["PATH": first.root ~ ":" ~ environment.get("PATH", "")], config);
	assert(run.status == 0, run.output);
	auto results = jsonParse!GitCommitSubjects(run.output).results;
	assert(results[0].status == GitReferenceStatus.not_found
		&& results[0].reason.canFind("git could not resolve objects"), run.output);
	assert(results[1] == GitCommitSubject(GitReferenceStatus.resolved, second.repo, next, "Next"), run.output);
}

unittest // A stalled formatter does not invalidate another repository's completed object exchange.
{
	import core.sys.posix.sys.stat : mkfifo;
	import std.conv : octal;
	import std.path : buildPath;
	import cydo.protocol : GitCommitReference;

	auto first = GitViewTestRepo("sha1");
	auto second = GitViewTestRepo("sha1");
	first.put("file", "old\n");
	second.put("file", "old\n");
	auto older = first.commit("Older");
	assert(second.commit("Older") == older);
	first.put("file", "new\n");
	second.put("file", "new\n");
	auto newer = first.commit("Newer");
	assert(second.commit("Newer") == newer);
	auto fifo = buildPath(first.root, "mailmap");
	assert(mkfifo((fifo ~ "\0").ptr, octal!600) == 0);
	first.git("config", "mailmap.file", fifo);
	auto command = buildSubjectsCommand(GitCommitSubjectsRequest([
		GitCommitReference(newer, [first.repo, second.repo]),
		GitCommitReference(older, [second.repo]),
	]));
	assert(readGitSubjects(first.gitPath, command, 2.seconds).results == [
		GitCommitSubject(GitReferenceStatus.resolved, second.repo, newer, "Newer"),
		GitCommitSubject(GitReferenceStatus.resolved, second.repo, older, "Older"),
	]);
}

unittest // Subject fallback requires well-framed formatter and cat-file output.
{
	import core.sys.posix.sys.stat : chmod;
	import std.conv : octal;
	import std.exception : collectException;
	import std.file : write;
	import std.path : buildPath;
	import cydo.protocol : GitCommitReference;

	auto first = GitViewTestRepo("sha1");
	auto second = GitViewTestRepo("sha1");
	first.put("file", "same\n");
	second.put("file", "same\n");
	auto oid = first.commit("Same");
	assert(second.commit("Same") == oid);
	auto command = buildSubjectsCommand(GitCommitSubjectsRequest([
		GitCommitReference(oid, [first.repo, second.repo]),
	]));
	auto wrapper = buildPath(first.root, "git");
	void writeWrapper(string process, string action)
	{
		write(wrapper, "#!/bin/sh\nrepo=\nprevious=\nfor arg do\n"
			~ "  if [ \"$previous\" = -C ]; then repo=$arg; fi\n"
			~ "  if [ \"$arg\" = '" ~ process ~ "' ] && [ \"$repo\" = '" ~ first.repo ~ "' ]; then\n"
			~ action ~ "\n  fi\n"
			~ "  previous=$arg\ndone\nexec '" ~ first.gitPath ~ "' \"$@\"\n");
		assert(chmod((wrapper ~ "\0").ptr, octal!755) == 0);
	}

	enum drain = "    while IFS= read -r oid; do :; done\n";
	writeWrapper("log", drain ~ "exit 128");
	assert(readGitSubjects(wrapper, command).results == [
		GitCommitSubject(GitReferenceStatus.resolved, second.repo, oid, "Same"),
	]);

	writeWrapper("log", drain ~ "printf 'invalid\\000'\nexit 128");
	auto failure = collectException(readGitSubjects(wrapper, command));
	enum reason = "unexpected git log object ID";
	assert(cast(GitMalformed) failure && failure.msg.canFind(reason), failure ? failure.msg : reason);

	enum reply = "IFS= read -r oid || exit 1\nprintf '%s commit 10\\n' \"$oid\"\n";
	writeWrapper("cat-file", reply ~ "exit 128");
	assert(readGitSubjects(wrapper, command).results == [
		GitCommitSubject(GitReferenceStatus.resolved, second.repo, oid, "Same"),
	]);
	writeWrapper("cat-file", reply ~ "printf 'unsolicited\\n'\nexit 0");
	assert(cast(GitMalformed) collectException(readGitSubjects(wrapper, command)));
}
