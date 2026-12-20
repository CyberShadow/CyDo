module cydo.workflow.workspace.project_repos;

import ae.utils.promise : Promise;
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
