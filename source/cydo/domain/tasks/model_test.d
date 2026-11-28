module cydo.domain.tasks.model_test;

version (unittest) import cydo.foundation.testing : ScopedEnv, initTestRepo, testGitEnvironment;

import cydo.domain.tasks.model : ProjectRepoResolution, resolveProjectRepo,
	resolveProjectRepoPath;

unittest
{
	import std.exception : assertThrown;
	import std.file : exists, mkdirRecurse, rmdirRecurse;
	import std.path : buildPath;
	import std.process : environment, execute, ProcessException;

	auto gitEnv = testGitEnvironment();

	auto root = buildPath("/tmp", "cydo-test-public-project-repo-resolution");
	if (exists(root))
		rmdirRecurse(root);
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

	ProjectRepoResolution plain = resolveProjectRepo(plainDir);
	assert(!plain.isGitCheckout);
	assert(plain.repoPath == plainDir);
	assert(resolveProjectRepoPath(plainDir) == plain.repoPath);

	ProjectRepoResolution checkout = resolveProjectRepo(repoDir);
	assert(checkout.isGitCheckout);
	assert(checkout.repoPath == repoDir);
	assert(resolveProjectRepoPath(repoDir) == checkout.repoPath);

	auto env = ScopedEnv(["PATH": buildPath(root, "without-git")]);
	assertThrown!ProcessException(resolveProjectRepo(failedProbeRepo));
}

unittest // Git's record terminator is separate from whitespace in the path.
{
	import std.file : exists, mkdirRecurse, rmdirRecurse, tempDir;
	import std.path : buildPath;
	import std.process : execute;

	auto gitEnv = testGitEnvironment();

	auto root = buildPath(tempDir(), "cydo-test-project-repo-trailing-space");
	if (exists(root))
		rmdirRecurse(root);
	auto repo = buildPath(root, "repository ");
	auto project = buildPath(repo, "subdirectory");
	mkdirRecurse(project);
	scope (exit) rmdirRecurse(root);

	initTestRepo(gitEnv, repo);
	assert(resolveProjectRepo(project) == ProjectRepoResolution(repo, true));
}
