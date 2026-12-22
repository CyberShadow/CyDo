module cydo.workflow.sessions.yield_gates;

import cydo.domain.task_types.definition : OutputType;
import cydo.domain.tasks.yield_gate : NaggedYieldGates, YieldGate;
import cydo.workflow.sessions.disk_usage : DiskEvaluation;
import cydo.workflow.sessions.shared_tmp_runs : SharedTmpExclusivity;
import cydo.runtime.storage.disk_usage : DiskCategory, maxDiskNixClosures,
	maxDiskNixLinksPerClosure, maxDiskUnmeasuredPaths;
import cydo.runtime.storage.nix_roots : nixClosureLabel;
import cydo.workflow.workspace.worktree : WorktreeHeadStatus, worktreeBranchName;
import std.typecons : Nullable;
import std.algorithm : sort, startsWith;
import std.conv : to;
import std.array : join;
import std.path : buildPath;
import std.range : take;

struct YieldGateFinding
{
	YieldGate gate;
	string detail;
	string[string] vars;

	bool found() const pure
	{
		return detail !is null;
	}
}

private enum yieldNotePrefix = "\n\nNote added after a pre-yield check: ";

string appendYieldNote(string outcome, string text)
{
	import std.string : strip;

	return text.strip.length ? outcome ~ yieldNotePrefix ~ text : outcome;
}

@("yield notes preserve the outcome and omit blank text")
unittest
{
	assert(appendYieldNote("main report", "") == "main report");
	assert(appendYieldNote("main report", " \t\n") == "main report");
	assert(appendYieldNote("main report", "first\nsecond")
		== "main report\n\nNote added after a pre-yield check: first\nsecond");
}

struct YieldProbeInput
{
	NaggedYieldGates nagged;
	int worktreeTid;
	string worktreePath, forkBasePath, reportPath;
	immutable(OutputType)[] outputs;
	bool hasWorktree, readOnly;
}

struct YieldOutputProbe
{
	string parentHead, dirtyStatus;
	bool hasCommits, statusFailed;
}

struct YieldGitProbes
{
	YieldOutputProbe[] outputs;
	WorktreeHeadStatus branch;
	bool reportExists;
	version (unittest) string missingOutputs;
}

YieldGateFinding evaluateOutputGate(YieldProbeInput input, YieldGitProbes probes) pure
{
	import std.algorithm : min;

	if (input.nagged.contains(YieldGate.outputs))
		return YieldGateFinding(YieldGate.outputs);
	version (unittest)
		if (probes.missingOutputs !is null)
			return YieldGateFinding(YieldGate.outputs, probes.missingOutputs);

	string[] missing;
	foreach (i, output; input.outputs)
	{
		final switch (output)
		{
		case OutputType.report:
			if (!probes.reportExists)
				missing ~= "report (expected at " ~ input.reportPath ~ ")";
			break;
		case OutputType.worktree:
			if (!input.hasWorktree)
				missing ~= "worktree (no worktree)";
			else if (!probes.outputs[i].hasCommits && !probes.outputs[i].statusFailed
				&& probes.outputs[i].dirtyStatus.length == 0)
				missing ~= "worktree (no changes — commit or leave uncommitted changes)";
			break;
		case OutputType.commit:
			if (!input.hasWorktree)
			{
				missing ~= "commit (no worktree)";
				break;
			}
			auto probe = probes.outputs[i];
			if (!probe.statusFailed && probe.dirtyStatus.length > 0)
				missing ~= "commit (worktree has uncommitted changes"
					~ " — commit all changes before finishing)\n"
					~ "git status:\n" ~ probe.dirtyStatus;
			else if (probe.parentHead.length == 0)
				missing ~= "commit (could not determine parent HEAD)";
			else if (!probe.hasCommits)
				missing ~= "commit (no commits in this worktree that aren't already in "
					~ "the parent worktree at " ~ probe.parentHead[0 .. min(8, $)]
					~ " — make at least one commit)";
			break;
		}
	}
	return YieldGateFinding(YieldGate.outputs,
		missing.length == 0 ? null : "Missing declared outputs: " ~ missing.join(", "));
}

YieldGateFinding checkYieldGates(YieldProbeInput input, YieldGitProbes probes) pure
{
	auto outputs = evaluateOutputGate(input, probes);
	if (outputs.found)
		return outputs;
	if (input.nagged.contains(YieldGate.worktreeBranch))
		return YieldGateFinding(YieldGate.worktreeBranch);
	return evaluateWorktreeBranchGate(probes.branch, input.worktreePath, input.worktreeTid);
}

YieldGateFinding evaluateWorktreeBranchGate(WorktreeHeadStatus status,
	string worktreePath, int worktreeTid) pure
{
	auto branch = worktreeBranchName(worktreeTid);
	if (status.branchTip is null || status.currentBranch == branch)
		return YieldGateFinding(YieldGate.worktreeBranch);
	return YieldGateFinding(YieldGate.worktreeBranch, "worktree off its branch", [
		"worktree_path": worktreePath,
		"branch": branch,
		"head": status.currentBranch.length == 0
			? "a detached HEAD at " ~ status.headSha : "branch `" ~ status.currentBranch ~ "`",
	]);
}

bool shouldEvaluateDiskCleanup(NaggedYieldGates nagged)
{
	return !nagged.contains(YieldGate.diskCleanup);
}

bool shouldRetryYieldGate(NaggedYieldGates nagged, YieldGateFinding finding)
{
	return finding.found && !nagged.contains(finding.gate);
}

YieldGateFinding checkDiskCleanupGate(DiskEvaluation evaluation, long threshold,
	string taskDir, string temporaryDir, string sharedTmpDir, string hostTemporaryDir,
	SharedTmpExclusivity sharedTmpExclusivity)
{
	return diskCleanupWarranted(evaluation, threshold)
		? YieldGateFinding(YieldGate.diskCleanup, "disk cleanup requested",
			diskCleanupVars(evaluation, DiskCleanupTrigger.pre_yield,
				taskDir, temporaryDir, sharedTmpDir, hostTemporaryDir,
				Nullable!SharedTmpExclusivity(sharedTmpExclusivity)))
		: YieldGateFinding(YieldGate.diskCleanup);
}

enum DiskCleanupTrigger { pre_yield, manual, scheduled }

bool diskCleanupWarranted(DiskEvaluation evaluation, long threshold)
{
	bool over = evaluation.usage.totalBytes >= threshold;
	foreach (entry; evaluation.nix.entries)
		over = over || entry.closureSize >= threshold;
	return over || evaluation.usage.unmeasured.length > 0;
}

string[string] diskCleanupVars(DiskEvaluation evaluation, DiskCleanupTrigger trigger,
	string taskDir, string temporaryDir, string sharedTmpDir, string hostTemporaryDir,
	Nullable!SharedTmpExclusivity sharedTmpExclusivity)
{
	string pathLabel(DiskCategory category, string relativePath)
	{
		return category.to!string ~ " " ~ (category == DiskCategory.sharedTemporary
			? buildPath(sharedTmpDir, relativePath) : relativePath);
	}
	struct DisplayPath
	{
		string path;
		DiskCategory category;
	}
	bool[DiskCategory] listedCategories;
	string[] paths;
	foreach (path; evaluation.usage.topPaths)
	{
		paths ~= to!string(path.bytes) ~ " " ~ pathLabel(path.category, path.relativePath);
		listedCategories[path.category] = true;
	}
	DisplayPath[] unmeasuredPaths;
	foreach (path; evaluation.usage.unmeasured)
		unmeasuredPaths ~= DisplayPath(pathLabel(path.category, path.relativePath), path.category);
	string[] unmeasured;
	foreach (path; unmeasuredPaths.sort!((a, b) => a.path < b.path).take(maxDiskUnmeasuredPaths))
	{
		unmeasured ~= path.path;
		listedCategories[path.category] = true;
	}
	if (unmeasuredPaths.length > maxDiskUnmeasuredPaths)
		unmeasured ~= "... and " ~ to!string(unmeasuredPaths.length - maxDiskUnmeasuredPaths) ~ " more";

	DisplayPath[string] displayLinkPaths;
	auto hostTemporaryPrefix = hostTemporaryDir ~ "/";
	foreach (link; evaluation.usage.symlinks)
		if (link.sharedRelativePath.length > 0)
			displayLinkPaths[link.linkPath] = DisplayPath(buildPath(sharedTmpDir,
				link.sharedRelativePath), DiskCategory.sharedTemporary);
		else if (link.linkPath.startsWith(hostTemporaryPrefix))
			displayLinkPaths[link.linkPath] = DisplayPath(buildPath(temporaryDir,
				link.linkPath[hostTemporaryPrefix.length .. $]), DiskCategory.temporary);
	string[] closures;
	auto sortedEntries = evaluation.nix.entries.dup.sort!((a, b) =>
		a.closureSize != b.closureSize ? a.closureSize > b.closureSize : a.storePath < b.storePath);
	foreach (entry; sortedEntries.take(maxDiskNixClosures))
	{
		DisplayPath[] linkPaths;
		foreach (path; entry.linkPaths)
			linkPaths ~= displayLinkPaths.get(path, DisplayPath(path));
		string[] displayedPaths;
		foreach (link; linkPaths.sort!((a, b) => a.path < b.path).take(maxDiskNixLinksPerClosure))
		{
			displayedPaths ~= link.path;
			listedCategories[link.category] = true;
		}
		auto links = displayedPaths.join(", ");
		if (entry.linkPaths.length > maxDiskNixLinksPerClosure)
			links ~= ", and "
				~ to!string(entry.linkPaths.length - maxDiskNixLinksPerClosure) ~ " more";
		closures ~= to!string(entry.closureSize) ~ " " ~ entry.storePath ~ " " ~ links;
	}
	if (evaluation.nix.entries.length > maxDiskNixClosures)
		closures ~= "... and "
			~ to!string(evaluation.nix.entries.length - maxDiskNixClosures) ~ " more closures";
	string attribution;
	if (!sharedTmpExclusivity.isNull) final switch (sharedTmpExclusivity.get)
	{
		case SharedTmpExclusivity.alone:
			attribution = "own";
			break;
		case SharedTmpExclusivity.withDescendants:
			attribution = "own_and_subtasks";
			break;
		case SharedTmpExclusivity.withOthers:
			attribution = "shared";
			break;
	}
	return [
		"shared_tmp_attribution": attribution,
		"task_dir": taskDir,
		"task_bytes": to!string(evaluation.usage.taskBytes),
		"temporary_dir": temporaryDir,
		"temporary_has_paths": DiskCategory.temporary in listedCategories ? "true" : "",
		"temporary_bytes": to!string(evaluation.usage.temporaryBytes),
		"shared_tmp_dir": sharedTmpDir,
		"shared_tmp_has_paths": DiskCategory.sharedTemporary in listedCategories ? "true" : "",
		"shared_tmp_bytes": to!string(evaluation.usage.sharedTemporaryBytes),
		"total_bytes": to!string(evaluation.usage.totalBytes),
		"trigger": trigger.to!string,
		"top_paths": paths.join("\n"),
		"remaining_file_count": evaluation.usage.remainingFileCount
			? to!string(evaluation.usage.remainingFileCount) : "",
		"remaining_file_bytes": to!string(evaluation.usage.remainingFileBytes),
		"unmeasured_paths": unmeasured.join("\n"),
		"nix_closures": closures.length ? nixClosureLabel ~ "\n" ~ closures.join("\n") : "",
		"has_fork_worktree": evaluation.hasForkWorktree ? "true" : "",
	];
}

unittest
{
	import cydo.workflow.sessions.disk_usage : DiskEvaluation;
	import cydo.runtime.storage.nix_roots : NixClosureEntry;

	DiskEvaluation evaluation;
	evaluation.usage.taskBytes = 120;
	evaluation.usage.temporaryBytes = -21;
	evaluation.usage.totalBytes = 99;
	assert(!checkDiskCleanupGate(evaluation, 100,
		"/task", "/tmp/task", "/tmp", "/host-tmp/task", SharedTmpExclusivity.withOthers).found);
	assert(checkDiskCleanupGate(evaluation, 99,
		"/task", "/tmp/task", "/tmp", "/host-tmp/task", SharedTmpExclusivity.withOthers).found);
	evaluation.usage.taskBytes = -30;
	evaluation.usage.temporaryBytes = 10;
	evaluation.usage.totalBytes = -20;
	assert(!checkDiskCleanupGate(evaluation, 1,
		"/task", "/tmp/task", "/tmp", "/host-tmp/task", SharedTmpExclusivity.withOthers).found);
	evaluation.usage = typeof(evaluation.usage).init;
	evaluation.nix.entries = [
		NixClosureEntry(["/task/first"], "/nix/store/first", 49),
		NixClosureEntry(["/task/second"], "/nix/store/second", 49),
	];
	assert(!checkDiskCleanupGate(evaluation, 50,
		"/task", "/tmp/task", "/tmp", "/host-tmp/task", SharedTmpExclusivity.withOthers).found);
	evaluation.nix.entries[1].closureSize = 50;
	auto finding = checkDiskCleanupGate(evaluation, 50,
		"/task", "/tmp/task", "/tmp", "/host-tmp/task", SharedTmpExclusivity.withOthers);
	assert(finding.found);
	assert(finding.gate == YieldGate.diskCleanup);
	assert(finding.vars["total_bytes"] == "0");
	assert(shouldRetryYieldGate(NaggedYieldGates.init, finding));
	auto nagged = NaggedYieldGates.init;
	nagged.mark(YieldGate.diskCleanup);
	assert(!shouldRetryYieldGate(nagged, finding));
	assert(!shouldEvaluateDiskCleanup(nagged));
}

unittest
{
	import cydo.runtime.storage.disk_usage : DiskEntry, DiskScanInput, DiskUnmeasured, aggregateDiskUsage;

	DiskEvaluation evaluation;
	auto taskFile = DiskEntry(DiskCategory.task, "output", "/task/output", 90, 1, 1);
	auto sharedFile = DiskEntry(DiskCategory.sharedTemporary, "scratch", "/host-tmp/scratch",
		10, 1, 2);
	evaluation.usage = aggregateDiskUsage(DiskScanInput.init, [taskFile], null);
	assert(!checkDiskCleanupGate(evaluation, 100,
		"/task", "/tmp/task", "/tmp", "/host-tmp/task", SharedTmpExclusivity.withOthers).found);

	evaluation.usage = aggregateDiskUsage(DiskScanInput.init, [taskFile, sharedFile], null);
	foreach (sharedTmpDir; ["/tmp", "/host-tmp"])
	{
		auto finding = checkDiskCleanupGate(evaluation, 100,
			"/task", "/tmp/task", sharedTmpDir, "/host-tmp/task", SharedTmpExclusivity.withOthers);
		assert(finding.found);
		assert(finding.vars["total_bytes"] == "100");
		assert(finding.vars["shared_tmp_bytes"] == "10");
		assert(finding.vars["shared_tmp_dir"] == sharedTmpDir);
		assert(finding.vars["top_paths"] == "90 task output\n10 sharedTemporary "
			~ buildPath(sharedTmpDir, "scratch"));
	}

	foreach (exclusivity, attribution; [
		SharedTmpExclusivity.alone: "own",
		SharedTmpExclusivity.withDescendants: "own_and_subtasks",
		SharedTmpExclusivity.withOthers: "shared",
	])
	{
		auto finding = checkDiskCleanupGate(evaluation, 100,
			"/task", "/tmp/task", "/tmp", "/host-tmp/task", exclusivity);
		assert(finding.vars["shared_tmp_attribution"] == attribution);
	}

	evaluation.usage.unmeasured = [
		DiskUnmeasured(DiskCategory.sharedTemporary, "blocked", "Permission denied"),
	];
	auto finding = checkDiskCleanupGate(evaluation, 101,
		"/task", "/tmp/task", "/tmp", "/host-tmp/task", SharedTmpExclusivity.withOthers);
	assert(finding.found);
	assert(finding.vars["unmeasured_paths"] == "sharedTemporary /tmp/blocked");
}

unittest
{
	import cydo.runtime.storage.disk_usage : DiskUnmeasured;

	DiskEvaluation evaluation;
	evaluation.usage.totalBytes = 99;
	assert(!checkDiskCleanupGate(evaluation, 100,
		"/task", "/tmp/task", "/tmp", "/host-tmp/task", SharedTmpExclusivity.withOthers).found);
	auto finding = checkDiskCleanupGate(evaluation, 98,
		"/task", "/tmp/task", "/tmp", "/host-tmp/task", SharedTmpExclusivity.withOthers);
	assert(finding.found);
	assert(finding.vars["unmeasured_paths"] == "");

	evaluation.usage.unmeasured = [
		DiskUnmeasured(DiskCategory.temporary, "nested/blocked", "Permission denied"),
	];
	finding = checkDiskCleanupGate(evaluation, 100,
		"/task", "/tmp/task", "/tmp", "/host-tmp/task", SharedTmpExclusivity.withOthers);
	assert(finding.found);
	assert(finding.vars["unmeasured_paths"] == "temporary nested/blocked");
}

unittest
{
	assert(!evaluateWorktreeBranchGate(WorktreeHeadStatus(null, "", "abc"),
		"/worktree", 7).found);
	assert(!evaluateWorktreeBranchGate(WorktreeHeadStatus("abc", "cydo/7", "abc"),
		"/worktree", 7).found);
}

unittest
{
	auto finding = evaluateWorktreeBranchGate(WorktreeHeadStatus("abc", "", "abc"),
		"/worktree", 7);
	assert(finding.found && finding.gate == YieldGate.worktreeBranch);
	assert(finding.vars["head"] == "a detached HEAD at abc");
	assert(finding.vars["branch"] == "cydo/7");
	assert(finding.vars["worktree_path"] == "/worktree");

	auto nagged = NaggedYieldGates.init;
	assert(shouldRetryYieldGate(nagged, finding));
	nagged.mark(YieldGate.worktreeBranch);
	assert(!shouldRetryYieldGate(nagged, finding));
}

unittest
{
	auto finding = evaluateWorktreeBranchGate(WorktreeHeadStatus("abc", "feature", "abc"),
		"/worktree", 7);
	assert(finding.found && finding.gate == YieldGate.worktreeBranch);
	assert(finding.vars["head"] == "branch `feature`");
}

@("Yield findings preserve output messages and respect gate priority")
unittest
{
	auto input = YieldProbeInput(worktreeTid: 7, worktreePath: "/checkout", reportPath: "/report",
		outputs: [OutputType.report, OutputType.worktree, OutputType.commit]);
	auto probes = YieldGitProbes(branch: WorktreeHeadStatus("abc", "", "abc"));
	assert(checkYieldGates(input, probes).detail
		== "Missing declared outputs: report (expected at /report), worktree (no worktree), commit (no worktree)");
	input.hasWorktree = true;
	probes.reportExists = true;
	probes.outputs = new YieldOutputProbe[3];
	assert(checkYieldGates(input, probes).detail == "Missing declared outputs: "
		~ "worktree (no changes — commit or leave uncommitted changes), commit (could not determine parent HEAD)");
	probes.outputs[1].statusFailed = true;
	probes.outputs[2].dirtyStatus = "?? file";
	assert(checkYieldGates(input, probes).detail == "Missing declared outputs: "
		~ "commit (worktree has uncommitted changes — commit all changes before finishing)\ngit status:\n?? file");
	probes.outputs[2] = YieldOutputProbe(parentHead: "0123456789");
	assert(checkYieldGates(input, probes).detail == "Missing declared outputs: "
		~ "commit (no commits in this worktree that aren't already in the parent worktree at 01234567 — make at least one commit)");
	input.nagged.mark(YieldGate.outputs);
	assert(checkYieldGates(input, probes).gate == YieldGate.worktreeBranch);
	assert(checkYieldGates(input, probes).vars["head"] == "a detached HEAD at abc");
	input.nagged.mark(YieldGate.worktreeBranch);
	assert(!checkYieldGates(input, probes).found);
}

@("disk cleanup gate bounds the rendered cleanup summary") unittest
{
	import cydo.runtime.storage.disk_usage : DiskUnmeasured;
	import cydo.runtime.storage.nix_roots : NixClosureEntry;
	import std.format : format;
	import std.string : splitLines;

	DiskEvaluation evaluation;
	foreach (size; 1 .. 26)
		evaluation.nix.entries ~= NixClosureEntry(
			[format("/task/root-%02d", size)], format("/nix/store/closure-%02d", size), size);
	evaluation.nix.entries[$ - 1].linkPaths = null;
	foreach_reverse (index; 0 .. 1000)
		evaluation.nix.entries[$ - 1].linkPaths ~= format("/task/result-%03d", index);
	foreach_reverse (index; 0 .. 30)
		evaluation.usage.unmeasured ~= DiskUnmeasured(DiskCategory.task,
			format("unmeasured-%02d", index), "Permission denied");

	auto finding = checkDiskCleanupGate(evaluation, 25,
		"/task", "/tmp/task", "/tmp", "/host-tmp/task", SharedTmpExclusivity.withOthers);
	assert(finding.found && finding.gate == YieldGate.diskCleanup);

	auto closures = finding.vars["nix_closures"].splitLines;
	assert(closures.length == 12);
	assert(closures[0] == nixClosureLabel);
	assert(closures[1] == "25 /nix/store/closure-25 "
		~ "/task/result-000, /task/result-001, /task/result-002, and 997 more");
	foreach (index; 2 .. 11)
	{
		auto size = 26 - index;
		assert(closures[index] == format("%d /nix/store/closure-%02d /task/root-%02d",
			size, size, size));
	}
	assert(closures[$ - 1] == "... and 15 more closures");

	auto unmeasured = finding.vars["unmeasured_paths"].splitLines;
	assert(unmeasured.length == 11);
	foreach (index; 0 .. 10)
		assert(unmeasured[index] == format("task unmeasured-%02d", index));
	assert(unmeasured[$ - 1] == "... and 20 more");

	size_t variableBytes;
	foreach (key, value; finding.vars)
		variableBytes += key.length + value.length;
	assert(variableBytes < 10_000);
}

@("disk cleanup gate selects links by their displayed paths") unittest
{
	import cydo.runtime.storage.disk_usage : DiskSymlink;
	import cydo.runtime.storage.nix_roots : NixClosureEntry;

	DiskEvaluation evaluation;
	evaluation.usage.symlinks = [
		DiskSymlink("/host-z/shared/a", "/nix/store/example", "a"),
		DiskSymlink("/host-z/shared/z", "/nix/store/example", "z"),
	];
	evaluation.nix.entries = [NixClosureEntry(
		["/host-z/shared/a", "/host-z/shared/z", "/task/m", "/task/n"],
		"/nix/store/example", 10)];

	auto finding = checkDiskCleanupGate(evaluation, 10,
		"/task", "/tmp/task", "/tmp", "/host-tmp/task", SharedTmpExclusivity.withOthers);
	assert(finding.vars["nix_closures"] == nixClosureLabel ~ "\n"
		~ "10 /nix/store/example /task/m, /task/n, /tmp/a, and 1 more");
}

unittest
{
    import std.file : rmdirRecurse;
    import cydo.foundation.testing : TestDir, testGitEnvironment;
    import cydo.workflow.workspace.worktree : addWorktree, setupTestRepo, testGit, worktreeHeadStatus;

    auto gitEnv = testGitEnvironment();

    auto repoDirScratch = TestDir("wt");
    auto repoDir = setupTestRepo(gitEnv, buildPath(repoDirScratch.path, "repo"));
    scope(exit) rmdirRecurse(repoDir);
    auto wtDir = buildPath(repoDir, "wt");
    addWorktree(repoDir, 130, wtDir);
    auto tip = testGit(wtDir, "rev-parse", "HEAD");
    testGit(wtDir, "switch", "--orphan", "scratch");

    auto status = worktreeHeadStatus(wtDir, 130);
    assert(status.currentBranch == "scratch");
    assert(status.headSha is null);
    assert(status.branchTip == tip);

    auto finding = evaluateWorktreeBranchGate(status, wtDir, 130);
    assert(finding.found && finding.gate == YieldGate.worktreeBranch);
    assert(finding.vars["head"] == "branch `scratch`");
}

@("manual disk cleanup builds variables below the automatic gate threshold")
unittest
{
	DiskEvaluation evaluation;
	auto manual = diskCleanupVars(evaluation, DiskCleanupTrigger.manual,
		"/task", "/tmp/task", "", "/host-tmp/task", Nullable!SharedTmpExclusivity.init);
	assert(manual["trigger"] == "manual" && "threshold_bytes" !in manual);
	auto finding = checkDiskCleanupGate(evaluation, 1, "/task", "/tmp/task", "/tmp",
		"/host-tmp/task", SharedTmpExclusivity.alone);
	assert(!finding.found);
	finding = checkDiskCleanupGate(evaluation, 0, "/task", "/tmp/task", "/tmp",
		"/host-tmp/task", SharedTmpExclusivity.alone);
	assert(finding.vars["trigger"] == "pre_yield" && "threshold_bytes" !in finding.vars);
}
