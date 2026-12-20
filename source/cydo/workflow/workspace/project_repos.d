module cydo.workflow.workspace.project_repos;

import ae.utils.promise : Promise, resolve;
import ae.utils.promise.concurrency : threadAsync;

import cydo.foundation.process : executeDetached;
version (unittest) import cydo.foundation.testing : checkedTestGit, initTestRepo, ScopedEnv, TestDir, testGitEnvironment;

import std.string : chomp;

struct ProjectRepoResolution
{
	string repoPath;
	bool isGitCheckout;
}

ProjectRepoResolution probeProjectRepo(string projectPath)
{
	assert(projectPath.length > 0);
	auto repoResult = executeDetached(["git", "-C", projectPath, "rev-parse", "--show-toplevel"]);
	auto repoRoot = repoResult.output.chomp("\n");
	return repoResult.status == 0 && repoRoot.length > 0
		? ProjectRepoResolution(repoRoot, true)
		: ProjectRepoResolution(projectPath, false);
}

ProjectRepoResolution[string] probeProjectRepos(immutable(string)[] paths)
{
	ProjectRepoResolution[string] results;
	foreach (path; paths)
		results[path] = probeProjectRepo(path);
	return results;
}

final class ProjectRepoRegistry
{
private:
	ProjectRepoResolution[string] entries_;
	Promise!(ProjectRepoResolution[string]) delegate(immutable(string)[]) runProbe_;

public:
	this(Promise!(ProjectRepoResolution[string]) delegate(immutable(string)[]) runProbe = null)
	{
		runProbe_ = runProbe is null ? paths => threadAsync(() => probeProjectRepos(paths)) : runProbe;
		entries_[""] = ProjectRepoResolution("", false);
	}

	Promise!void admit(const(string)[] paths)
	{
		auto unknown = unpublished(paths);
		if (unknown.length == 0)
			return resolve();
		return runProbe_(unknown.idup).then(&publish);
	}

	/// Synchronous startup admission before the event loop starts.
	void admitBeforeLoop(const(string)[] paths)
	{
		publish(probeProjectRepos(unpublished(paths).idup));
	}

	private string[] unpublished(const(string)[] paths)
	{
		bool[string] seen;
		string[] unknown;
		foreach (path; paths)
		{
			if (path !in entries_ && path !in seen)
			{
				seen[path] = true;
				unknown ~= path;
			}
		}
		return unknown;
	}

	private void publish(ProjectRepoResolution[string] results)
	{
		foreach (path, resolution; results)
			entries_.require(path, resolution);
	}

	ProjectRepoResolution lookup(string projectPath)
	{
		if (auto entry = projectPath in entries_)
			return *entry;
		// Transitional until every task path is admitted before use.
		auto result = probeProjectRepo(projectPath);
		entries_[projectPath] = result;
		return result;
	}
}

unittest
{
	import std.file : exists, mkdirRecurse, rmdirRecurse, write;
	import std.path : buildPath;

	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("dt");
	auto root = buildPath(scratch.path, "cydo-task-data-is-git-checkout");
	scope (exit)
		if (exists(root))
			rmdirRecurse(root);

	auto plainDir = buildPath(root, "plain");
	auto repoRoot = buildPath(root, "repository");
	auto nestedDir = buildPath(repoRoot, "nested");
	auto linkedCheckout = buildPath(root, "linked");
	mkdirRecurse(plainDir);
	mkdirRecurse(repoRoot);

	auto plainTask = probeProjectRepo(plainDir);
	assert(!plainTask.isGitCheckout);
	assert(plainTask.repoPath == plainDir);

	initTestRepo(gitEnv, repoRoot);

	write(buildPath(repoRoot, "README.md"), "checkout fixture\n");
	checkedTestGit(["-C", repoRoot, "add", "README.md"]);
	checkedTestGit(["-C", repoRoot, "commit", "-qm", "initial fixture"]);
	mkdirRecurse(nestedDir);
	checkedTestGit(["-C", repoRoot, "worktree", "add", "--detach", linkedCheckout]);

	auto rootTask = probeProjectRepo(repoRoot);
	assert(rootTask.isGitCheckout);
	assert(rootTask.repoPath == repoRoot);

	auto nestedTask = probeProjectRepo(nestedDir);
	assert(nestedTask.isGitCheckout);
	assert(nestedTask.repoPath == repoRoot);

	auto linkedTask = probeProjectRepo(linkedCheckout);
	assert(linkedTask.isGitCheckout);
	assert(linkedTask.repoPath == linkedCheckout);
}

unittest
{
	import std.exception : assertThrown;
	import std.file : exists, mkdirRecurse, rmdirRecurse;
	import std.path : buildPath;
	import std.process : ProcessException;

	auto gitEnv = testGitEnvironment();

	auto scratch = TestDir("dt");
	auto root = buildPath(scratch.path, "cydo-project-repo-resolution-cache-after-probe-error");
	scope (exit)
		if (exists(root))
			rmdirRecurse(root);

	auto repoRoot = buildPath(root, "repository");
	mkdirRecurse(repoRoot);
	initTestRepo(gitEnv, repoRoot);

	auto registry = new ProjectRepoRegistry();

	// Make the first real Git probe fail, then allow the retry to resolve it.
	{
		auto env = ScopedEnv(["PATH": buildPath(root, "without-git")]);
		assertThrown!ProcessException(registry.lookup(repoRoot));
	}
	auto resolution = registry.lookup(repoRoot);
	assert(resolution.repoPath == repoRoot);
	assert(resolution.isGitCheckout);
}

unittest
{
	import std.exception : assertThrown;
	import std.file : exists, mkdirRecurse, rmdirRecurse;
	import std.path : buildPath;
	import std.process : ProcessException;

	auto gitEnv = testGitEnvironment();

	auto scratch = TestDir("dt");
	auto root = buildPath(scratch.path, "cydo-test-public-project-repo-resolution");
	scope (exit)
		if (exists(root))
			rmdirRecurse(root);

	auto plainDir = buildPath(root, "plain");
	auto repoDir = buildPath(root, "repository");
	auto failedProbeRepo = buildPath(root, "probe-failure-repository");
	mkdirRecurse(plainDir);
	mkdirRecurse(repoDir);
	mkdirRecurse(failedProbeRepo);
	initTestRepo(gitEnv, repoDir);
	initTestRepo(gitEnv, failedProbeRepo);

	ProjectRepoResolution plain = probeProjectRepo(plainDir);
	assert(!plain.isGitCheckout);
	assert(plain.repoPath == plainDir);

	ProjectRepoResolution checkout = probeProjectRepo(repoDir);
	assert(checkout.isGitCheckout);
	assert(checkout.repoPath == repoDir);

	auto env = ScopedEnv(["PATH": buildPath(root, "without-git")]);
	assertThrown!ProcessException(probeProjectRepo(failedProbeRepo));
}

unittest // Git's record terminator is separate from whitespace in the path.
{
	import std.file : exists, mkdirRecurse, rmdirRecurse;
	import std.path : buildPath;

	auto gitEnv = testGitEnvironment();

	auto scratch = TestDir("dt");
	auto root = buildPath(scratch.path, "cydo-test-project-repo-trailing-space");
	auto repo = buildPath(root, "repository ");
	auto project = buildPath(repo, "subdirectory");
	mkdirRecurse(project);
	scope (exit) rmdirRecurse(root);

	initTestRepo(gitEnv, repo);
	assert(probeProjectRepo(project) == ProjectRepoResolution(repo, true));
}

@("The empty project is immediately available without probing")
unittest
{
	size_t probes;
	auto registry = new ProjectRepoRegistry((immutable(string)[]) {
		++probes;
		return resolve((ProjectRepoResolution[string]).init);
	});
	assert(registry.lookup("") == ProjectRepoResolution("", false));
	assert(probes == 0);
}

@("Admission probes only distinct unpublished paths")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	string[][] probes;
	auto registry = new ProjectRepoRegistry((immutable(string)[] paths) {
		probes ~= paths.dup;
		ProjectRepoResolution[string] result;
		foreach (path; paths)
			result[path] = ProjectRepoResolution(path ~ "-root", true);
		return resolve(result);
	});
	registry.admit(["/b"]).ignoreResult();
	drainNextTicks();
	assert(probes == [["/b"]]);

	registry.admit(["/a", "/b", "/a", ""]).ignoreResult();
	drainNextTicks();
	assert(probes == [["/b"], ["/a"]]);
	assert(registry.lookup("/a") == ProjectRepoResolution("/a-root", true));
	registry.admit(["/a", "", "/b"]).ignoreResult();
	drainNextTicks();
	assert(probes == [["/b"], ["/a"]]);
}

@("Overlapping admissions retain the first published result")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	Promise!(ProjectRepoResolution[string])[] probes;
	auto registry = new ProjectRepoRegistry((immutable(string)[] paths) {
		assert(paths == ["/a"]);
		probes ~= new Promise!(ProjectRepoResolution[string]);
		return probes[$ - 1];
	});
	auto earlier = registry.admit(["/a"]);
	auto later = registry.admit(["/a"]);
	assert(probes.length == 2);

	size_t completed;
	earlier.then({ ++completed; }).ignoreResult();
	later.then({ ++completed; }).ignoreResult();
	auto winner = ProjectRepoResolution("/first-published", true);
	probes[1].fulfill(["/a": winner]);
	drainNextTicks();
	assert(completed == 1 && registry.lookup("/a") == winner);
	probes[0].fulfill(["/a": ProjectRepoResolution("/later-published", true)]);
	drainNextTicks();
	assert(completed == 2 && registry.lookup("/a") == winner);
}

@("A rejected admission can be retried")
unittest
{
	import cydo.foundation.testing : drainNextTicks;

	Promise!(ProjectRepoResolution[string])[] probes;
	auto registry = new ProjectRepoRegistry((immutable(string)[] paths) {
		assert(paths == ["/a"]);
		probes ~= new Promise!(ProjectRepoResolution[string]);
		return probes[$ - 1];
	});
	auto failure = new Exception("probe failed");
	Exception rejection;
	registry.admit(["/a"]).then({
		assert(false, "Rejected probe fulfilled admission");
	}, (Exception error) { rejection = error; }).ignoreResult();
	probes[0].reject(failure);
	drainNextTicks();
	assert(rejection is failure);

	registry.admit(["/a"]).ignoreResult();
	assert(probes.length == 2);
	auto resolution = ProjectRepoResolution("/retry-root", true);
	probes[1].fulfill(["/a": resolution]);
	drainNextTicks();
	assert(registry.lookup("/a") == resolution);
}

@("Startup admission resolves projects synchronously and skips published paths")
unittest
{
	import std.file : mkdirRecurse;
	import std.path : buildPath;

	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("repo-startup");
	auto plain = buildPath(scratch.path, "plain");
	auto repo = buildPath(scratch.path, "repo");
	auto nested = buildPath(repo, "nested");
	mkdirRecurse(plain);
	mkdirRecurse(nested);
	initTestRepo(gitEnv, repo);

	auto registry = new ProjectRepoRegistry((immutable(string)[]) {
		assert(false, "Startup admission used the asynchronous probe");
		return Promise!(ProjectRepoResolution[string]).init;
	});
	registry.admitBeforeLoop([plain, nested, ""]);
	{
		auto env = ScopedEnv(["PATH": buildPath(scratch.path, "without-git")]);
		registry.admitBeforeLoop([plain, nested, ""]);
		assert(registry.lookup(plain) == ProjectRepoResolution(plain, false));
		assert(registry.lookup(nested) == ProjectRepoResolution(repo, true));
		assert(registry.lookup("") == ProjectRepoResolution("", false));
	}
}

@("Startup probe failure propagates and leaves the path eligible for admission")
unittest
{
	import std.exception : assertThrown;
	import std.path : buildPath;
	import std.process : ProcessException;
	import cydo.foundation.testing : drainNextTicks;

	auto gitEnv = testGitEnvironment();
	auto scratch = TestDir("repo-startup-failure");
	auto project = scratch.path;
	string[][] probes;
	auto resolution = ProjectRepoResolution(project, false);
	auto registry = new ProjectRepoRegistry((immutable(string)[] paths) {
		probes ~= paths.dup;
		return resolve([project: resolution]);
	});
	{
		auto env = ScopedEnv(["PATH": buildPath(project, "without-git")]);
		assertThrown!ProcessException(registry.admitBeforeLoop([project]));
	}
	registry.admit([project]).ignoreResult();
	drainNextTicks();
	assert(probes == [[project]]);
	assert(registry.lookup(project) == resolution);
}
