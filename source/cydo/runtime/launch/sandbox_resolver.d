module cydo.runtime.launch.sandbox_resolver;

import std.traits : FieldNameTuple;
import cydo.foundation.json : isOwnedJson;
import cydo.foundation.platform.process : EnvironmentEntry, mergeProcessEnvironment,
	processEnvironmentKey, processEnvironmentSnapshot;
version (Windows) import cydo.foundation.platform.process : validateProcessEnvironment;
import cydo.foundation.platform.features : Feature, Platform, currentPlatform, requireFeature;
import cydo.runtime.launch.environment : nativeProfileHomeVariable;

version (unittest) import cydo.foundation.testing : TestDir, ScopedEnv;

import std.algorithm : canFind, sort, startsWith;
import std.array : join;
import std.exception : enforce;
version (linux) import cydo.foundation.platform.fs : attributesAreDirectory, attributesAreDevice, isReadableRegularFile, readLink;
import std.file : exists, getAttributes, isFile, isSymlink, mkdirRecurse;
import std.format : format;
import std.logger : warningf;
import std.path : buildNormalizedPath, buildPath, dirName, isAbsolute, pathSplitter, relativePath;

import std.stdio : File;
import std.typecons : Tuple;
import cydo.foundation.platform.path : expandAllTildes, existingPathAttributes;
import cydo.foundation.host_process : executeDetached;
import std.string : lastIndexOf, strip;

import cydo.foundation.platform.fs : realPath;

import configy.attributes : SetInfo;
import djinja.ast.node : RawNode, TemplateNode;
import djinja.render : Render;

import cydo.runtime.config : GitIdentityConfig, PathMode, SandboxConfig;
import cydo.runtime.launch.sandbox_paths : PathAccess, PlannedSandboxMount,
	PlannedSandboxSymlink, SandboxMountPlan, SandboxPathOrigin, SandboxPathOriginKind,
	SandboxPaths, SandboxPathView;
import cydo.runtime.launch.types : AgentSandboxConfig, ResolvedSandbox, TaskIsolationOverrides;

/// Absolute path to the currently running cydo binary, resolved at
/// module init to avoid /proc/self/exe returning a "(deleted)" suffix
/// after the binary is replaced by a rebuild.
immutable string cydoBinaryPath;
shared static this()
{
	import std.file : thisExePath;
	cydoBinaryPath = thisExePath();
}

/// Get the directory containing the cydo binary.
string cydoBinaryDir()
{
	auto path = cydoBinaryPath;
	return path.length > 0 ? dirName(path) : "";
}

/// Resolve declarations in built-in, global, configured-agent, and workspace
/// order before applying task read-only and agent requirements.
ResolvedSandbox resolveSandbox(const SandboxConfig global, const SandboxConfig agentTypeConfig,
	const SandboxConfig workspace, AgentSandboxConfig agent, string projectDir,
	string wsRoot = "",
	bool readOnly = false, TaskIsolationOverrides isolation = TaskIsolationOverrides.init,
	const string[string] preparedEnv = null)
{
	static if (currentPlatform == Platform.windows)
		validateSandboxIsolation(global, agentTypeConfig, workspace, isolation,
			"agents['" ~ agent.agentName ~ "'].sandbox", "workspaces['" ~ agent.workspaceName ~ "'].sandbox");
	ResolvedSandbox result;

	// Built-in declarations are deliberately first so every selected config
	// layer can replace the same normalized path.
	if (wsRoot.length > 0)
		result.paths.set(wsRoot, PathMode.ro,
			SandboxPathOrigin(SandboxPathOriginKind.builtinDefault,
				"workspace-root", "workspace root default"));

	if (projectDir.length > 0)
		result.paths.set(projectDir, PathMode.rw,
			SandboxPathOrigin(SandboxPathOriginKind.builtinDefault,
				"project", "project default"));

	result.paths.applyConfigLayer(global.paths,
		SandboxPathOrigin(SandboxPathOriginKind.globalConfig, "global", "sandbox.paths"));
	result.paths.applyConfigLayer(agentTypeConfig.paths,
		SandboxPathOrigin(SandboxPathOriginKind.agentConfig, agent.agentName,
			"sandbox.paths"));
	result.paths.applyConfigLayer(workspace.paths,
		SandboxPathOrigin(SandboxPathOriginKind.workspaceConfig, agent.workspaceName,
			"sandbox.paths"));

	if (readOnly)
		result.paths.applyTaskReadOnly(SandboxPathOrigin(
			SandboxPathOriginKind.taskReadOnly, "task", "task read-only"));

	// Merge env: global, then per-agent, then workspace overrides
	mergeProcessEnvironment(result.env, global.env);
	mergeProcessEnvironment(result.env, agentTypeConfig.env);
	mergeProcessEnvironment(result.env, workspace.env);

	// Agent requirements run after declarations and task read-only processing.
	// Agent sandbox setup sees the merged config env so binary/path resolution
	// can honor sandbox.env overrides such as PATH. Render the driver's
	// additions and skip evaluating any configured values it replaced.
	// HOME-relative launch requirements use the rendered child environment
	// through NativeHistoryRule.homeSupportRequirements.
	agent.configureSandbox(result.paths, result.env, result.driverEnv);
	foreach (entry; result.driverEnv)
		result.env.remove(processEnvironmentKey(result.env, entry.name));
	requireCydoBinary(result.paths);

	renderResolvedEnv(result.env, preparedEnv);
	resolveGitIdentity(result, agent.gitName, agent.gitEmail,
		global.git, agentTypeConfig.git, workspace.git);
	resolveIsolationFlags(result, global, agentTypeConfig, workspace, isolation);

	return result;
}

/// Resolve sandbox for project discovery without an agent layer.
ResolvedSandbox resolveSandboxForDiscovery(const SandboxConfig global, const SandboxConfig workspace,
	string wsRoot, string workspaceName)
{
	static if (currentPlatform == Platform.windows)
		validateSandboxIsolation(global, SandboxConfig.init, workspace, TaskIsolationOverrides.init,
			null, "workspaces['" ~ workspaceName ~ "'].sandbox");
	ResolvedSandbox result;

	if (wsRoot.length > 0)
		result.paths.set(wsRoot, PathMode.ro,
			SandboxPathOrigin(SandboxPathOriginKind.builtinDefault,
				"workspace-root", "discovery workspace root default"));

	result.paths.applyConfigLayer(global.paths,
		SandboxPathOrigin(SandboxPathOriginKind.globalConfig, "global", "sandbox.paths"));
	result.paths.applyConfigLayer(workspace.paths,
		SandboxPathOrigin(SandboxPathOriginKind.workspaceConfig, workspaceName,
			"sandbox.paths"));

	requireCydoBinary(result.paths);

	result.paths.applyDiscoveryReadOnly(SandboxPathOrigin(
		SandboxPathOriginKind.discoveryReadOnly, "discovery", "terminal read-only"));

	// Merge env: global, then workspace overrides
	mergeProcessEnvironment(result.env, global.env);
	mergeProcessEnvironment(result.env, workspace.env);
	renderResolvedEnv(result.env);
	resolveIsolationFlags(result, global, workspace);

	return result;
}

private void requireCydoBinary(ref SandboxPaths paths)
{
	paths.requireReadVisible(cydoBinaryDir(),
		SandboxPathOrigin(SandboxPathOriginKind.launchRequirement, "sandbox",
			"CyDo binary directory"));
}

/// The values or failures of the read-only Git commands for a checkout.
struct GitMetadata
{
	private string checkoutPath;
	private MetadataProbe!string gitDir, commonDir;
	private MetadataProbe!bool worktreeConfig;
}

static foreach (field; FieldNameTuple!GitMetadata)
	static if (field != "gitDir" && field != "commonDir" && field != "worktreeConfig")
		static assert(isOwnedJson!(typeof(__traits(getMember, GitMetadata, field))));
// Each excluded field is a MetadataProbe, guarded at its declaration.

private struct MetadataProbe(T)
{
	T value;
	Exception failure;
	static foreach (field; FieldNameTuple!(MetadataProbe!T))
		static if (field != "failure")
			static assert(isOwnedJson!(typeof(__traits(getMember, MetadataProbe!T, field))));

	T require()
	{
		if (failure !is null)
			throw failure;
		return value;
	}
}

/// Run the host Git commands without changing checkout files or CyDo state.
GitMetadata probeGitMetadata(string checkoutPath)
{
	import std.exception : collectException;

	GitMetadata metadata;
	metadata.checkoutPath = checkoutPath;
	metadata.gitDir.failure = collectException(resolveGitMetadataPath(checkoutPath, "--git-dir"),
		metadata.gitDir.value);
	if (metadata.gitDir.failure !is null)
		return metadata;
	metadata.commonDir.failure = collectException(resolveGitMetadataPath(checkoutPath, "--git-common-dir"),
		metadata.commonDir.value);
	if (metadata.commonDir.failure !is null)
		return metadata;
	metadata.worktreeConfig.failure = collectException(worktreeConfigEnabled(checkoutPath),
		metadata.worktreeConfig.value);
	return metadata;
}

private string resolveGitMetadataPath(string checkoutPath, string flag)
{
	auto result = executeDetached(["git", "-C", checkoutPath, "rev-parse",
		"--path-format=absolute", flag]);
	auto metadataPath = result.output.strip;
	enforce(result.status == 0 && metadataPath.length > 0 && isAbsolute(metadataPath),
		"Failed to resolve Git metadata " ~ flag ~ " for " ~ checkoutPath
		~ ": " ~ result.output);
	return metadataPath;
}

/// Grant both metadata directories and protect files that affect host Git execution.
void grantGitMetadata(ref SandboxPaths paths, GitMetadata metadata, PathAccess access,
	SandboxPathOrigin baseOrigin)
{
	applyGitMetadata(paths, metadata.checkoutPath, access, baseOrigin,
		metadata.gitDir.require(), metadata.commonDir.require(), metadata.worktreeConfig.require());
}

version (unittest) void grantGitMetadata(ref SandboxPaths paths, string checkoutPath, PathAccess access,
	SandboxPathOrigin baseOrigin)
{
	applyGitMetadata(paths, checkoutPath, access, baseOrigin,
		resolveGitMetadataPath(checkoutPath, "--git-dir"),
		resolveGitMetadataPath(checkoutPath, "--git-common-dir"),
		worktreeConfigEnabled(checkoutPath));
}

private void applyGitMetadata(ref SandboxPaths paths, string checkoutPath, PathAccess access,
	SandboxPathOrigin baseOrigin, lazy string resolveGitDir, lazy string resolveCommonDir,
	lazy bool hasWorktreeConfig)
{
	auto gitDir = resolveGitDir;
	paths.require(gitDir, access, metadataOrigin(baseOrigin, "--git-dir"));
	auto commonDir = resolveCommonDir;
	paths.require(commonDir, access, metadataOrigin(baseOrigin, "--git-common-dir"));

	auto config = buildPath(commonDir, "config");
	enforce(exists(config), "Missing Git config: " ~ config);
	auto hooks = buildPath(commonDir, "hooks");
	mkdirRecurse(hooks);
	alias Guard = Tuple!(string, "path", string, "detail");
	auto guards = [Guard(config, "config"), Guard(hooks, "hooks")];
	auto gitfile = buildPath(checkoutPath, ".git");
	// A gitfile redirects Git. A .git directory is already mounted by the grant.
	if (isFile(gitfile))
		guards ~= Guard(gitfile, "gitfile");
	if (gitDir != commonDir)
	{
		auto commondir = buildPath(gitDir, "commondir");
		getAttributes(commondir);
		guards ~= Guard(commondir, "commondir");
	}
	if (hasWorktreeConfig)
	{
		foreach (dir; gitDir == commonDir ? [commonDir] : [commonDir, gitDir])
		{
			auto worktreeConfig = buildPath(dir, "config.worktree");
			if (!exists(worktreeConfig))
				File(worktreeConfig, "a").close();
			guards ~= Guard(worktreeConfig, "worktree config");
		}
	}
	foreach (guard; guards)
		paths.guardExactReadOnly(guard.path, SandboxPathOrigin(
			SandboxPathOriginKind.exactReadOnly, baseOrigin.scope_, "Git " ~ guard.detail));
}

private SandboxPathOrigin metadataOrigin(SandboxPathOrigin origin, string flag)
{
	origin.detail = origin.detail.length > 0 ? origin.detail ~ " " ~ flag : flag;
	return origin;
}

private bool worktreeConfigEnabled(string checkoutPath)
{
	auto result = executeDetached(["git", "-C", checkoutPath, "config", "--local",
		"--type=bool", "--default=false", "--get", "extensions.worktreeConfig"]);
	enforce(result.status == 0,
		"Failed to read Git worktree config setting for " ~ checkoutPath ~ ": " ~ result.output);
	return result.output.strip == "true";
}

/// Resolve the namespace policy for server helpers, which have no workspace or agent.
bool globalUsesBwrap(const SandboxConfig global)
{
	ResolvedSandbox resolved;
	resolveIsolationFlags(resolved, global, SandboxConfig.init);
	return resolved.useBwrap;
}

private:

/// Produce mounts from a detached logical snapshot without changing the
/// registry, together with the renderer's built-in mounts and symlinks.
///
/// Every mount is placed at the physical (fully symlink-resolved) host path
/// of its logical spelling, and each host symlink a spelling traverses is
/// recreated unless a host-content mount already exposes it. The sandbox
/// therefore resolves both the logical spelling and the physical path the
/// way the host does, which is what host tools recording canonical paths
/// (e.g. Git worktree backlinks) rely on.
///
/// Registry mounts take precedence over built-in host binds at the same
/// destination. A hidden host directory is masked where a bind would expose
/// it. An optional prior bind represents a mount already emitted by the
/// renderer, before any mounts in the plan. Renderer-specific validation
/// runs on the resolved mounts before the planner applies masks. The plan
/// lists the regular readable files exposed by default reads. It adds a
/// read-only bind only when no existing mount covers the file.
version (linux)
public SandboxMountPlan planMounts(
	const ref SandboxPaths paths,
	const PathMode[string] builtinMounts,
	const PlannedSandboxSymlink[] builtinSymlinks,
	string hiddenHostDirectory = null,
	PlannedSandboxMount priorBind = PlannedSandboxMount.init,
	void function(const ref PlannedSandboxMount) validateMount = null,
	const string[] defaultReadPaths = null)
{
	string[string] symlinkTargets;
	void recordSymlink(PlannedSandboxSymlink symlink)
	{
		if (auto target = symlink.location in symlinkTargets)
		{
			enforce(*target == symlink.target,
				format("sandbox symlink %s planned with conflicting targets %s and %s",
					symlink.location, *target, symlink.target));
			return;
		}
		symlinkTargets[symlink.location] = symlink.target;
	}
	foreach (symlink; builtinSymlinks)
		recordSymlink(symlink);

	SandboxMountPlan plan;
	string[] firstLogicalPaths;
	size_t[string] destinationIndexes;
	foreach (view; paths.snapshot)
	{
		if (existingPathAttributes(view.path) == 0)
		{
			warningf("sandbox: skipping non-existent path: %s", view.path);
			continue;
		}

		auto destination = resolvePhysicalPath(view.path, &recordSymlink);
		auto source = isHostContent(view.effectiveMode) ? destination : "";
		auto origins = viewOrigins(view);
		if (auto index = destination in destinationIndexes)
		{
			ref existing = plan.mounts[*index];
			enforce(existing.source == source && existing.mode == view.effectiveMode,
				format("sandbox mount planning ambiguity at destination %s: "
					~ "logical paths %s (%s; origins %s) and %s (%s; origins %s) "
					~ "produce incompatible mounts (sources %s and %s)",
					existing.destination, firstLogicalPaths[*index], existing.mode,
					describeOrigins(existing.origins), view.path, view.effectiveMode,
					describeOrigins(origins), existing.source, source));
			existing.origins ~= origins;
			continue;
		}

		destinationIndexes[destination] = plan.mounts.length;
		firstLogicalPaths ~= view.path;
		plan.mounts ~= PlannedSandboxMount(source, destination, view.effectiveMode,
			origins);
	}

	foreach (hostPath, mode; builtinMounts)
	{
		assert(isHostContent(mode), "ordinary built-in sandbox mounts carry host content");
		auto destination = resolvePhysicalPath(hostPath, &recordSymlink);
		if (destination in destinationIndexes)
			continue;
		destinationIndexes[destination] = plan.mounts.length;
		plan.mounts ~= PlannedSandboxMount(destination, destination, mode,
			[SandboxPathOrigin(SandboxPathOriginKind.builtinDefault, "renderer", hostPath)]);
	}
	foreach (ref mount; plan.mounts)
	{
		if (mount.mode == PathMode.dev)
		{
			auto attributes = getAttributes(mount.source);
			enforce(attributesAreDevice(attributes) || attributesAreDirectory(attributes),
				format("sandbox dev mount %s must be a character device, block device, or directory (origins %s)",
					mount.source, describeOrigins(mount.origins)));
		}
		if (validateMount !is null)
			validateMount(mount);
	}

	auto hidden = hiddenHostDirectory.length ? realPath(hiddenHostDirectory) : null;
	if (hidden.length)
	{
		void rejectNestedHostBind(string source)
		{
			enforce(!isStrictlyInside(source, hidden),
				"Cannot bind a path inside the CyDo control directory: " ~ source);
		}
		foreach (ref mount; plan.mounts)
			if (isHostContent(mount.mode))
				rejectNestedHostBind(mount.source);
		foreach (location, _; symlinkTargets)
			rejectNestedHostBind(location);

		string priorMask;
		if (priorBind.source.length)
		{
			rejectNestedHostBind(priorBind.source);
			if (hidden == priorBind.source || isStrictlyInside(hidden, priorBind.source))
			{
				auto aliasPath = buildNormalizedPath(priorBind.destination,
					relativePath(hidden, priorBind.source));
				// The renderer emits the prior bind before regular mounts.
				if (deepestCoveringMount(plan.mounts, aliasPath) is null)
					priorMask = aliasPath;
			}
		}

		auto covering = deepestCoveringMount(plan.mounts, hidden);
		auto maskOrigin = SandboxPathOrigin(SandboxPathOriginKind.builtinDefault,
			"renderer", hiddenHostDirectory);
		if (covering !is null && isHostContent(covering.mode))
		{
			// Replace an exact bind, or cover the directory exposed by its parent.
			if (covering.destination == hidden)
				plan.mounts[destinationIndexes[hidden]] = PlannedSandboxMount(
					"", hidden, PathMode.empty_dir, [maskOrigin]);
			else
				plan.mounts ~= PlannedSandboxMount("", hidden, PathMode.empty_dir, [maskOrigin]);
		}
		if (priorMask.length)
			plan.mounts ~= PlannedSandboxMount("", priorMask, PathMode.empty_dir, [maskOrigin]);
	}

	defaultPaths: foreach (path; defaultReadPaths)
	{
		if (!isReadableRegularFile(path))
			continue;
		PlannedSandboxSymlink[] traversed;
		auto destination = resolvePhysicalPath(path, (link) { traversed ~= link; });
		foreach (link; traversed)
		{
			if (hidden.length && (link.location == hidden || isStrictlyInside(link.location, hidden)))
				continue defaultPaths;
			auto covering = deepestCoveringMount(plan.mounts, link.location);
			if (covering !is null && !isHostContent(covering.mode))
				continue defaultPaths;
		}

		if (hidden.length && (destination == hidden || isStrictlyInside(destination, hidden)))
			continue;
		auto covering = deepestCoveringMount(plan.mounts, destination);
		if (covering !is null && !isHostContent(covering.mode))
			continue;
		if (covering is null)
		{
			plan.mounts ~= PlannedSandboxMount(destination, destination, PathMode.ro,
				[SandboxPathOrigin(SandboxPathOriginKind.builtinDefault, "renderer", path)]);
			if (validateMount !is null)
				validateMount(plan.mounts[$ - 1]);
		}
		foreach (link; traversed)
			recordSymlink(link);
		plan.visibleDefaultReadPaths ~= path;
	}

	foreach (ref mount; plan.mounts)
		sortAndDeduplicateOrigins(mount.origins);
	plan.mounts.sort!((left, right) => left.destination.length != right.destination.length
		? left.destination.length < right.destination.length
		: left.destination < right.destination);

	foreach (location, target; symlinkTargets)
		if (!isExposedByHostMount(plan.mounts, location))
			plan.symlinks ~= PlannedSandboxSymlink(location, target);
	plan.symlinks.sort!((left, right) => left.location < right.location);
	return plan;
}

version (linux)
const(PlannedSandboxMount)* deepestCoveringMount(const PlannedSandboxMount[] mounts, string path)
{
	const(PlannedSandboxMount)* covering;
	foreach (ref mount; mounts)
		if ((path == mount.destination || isStrictlyInside(path, mount.destination))
			&& (covering is null || mount.destination.length > covering.destination.length))
			covering = &mount;
	return covering;
}

/// Resolve `logical` the way the host kernel does, reporting each symlink
/// traversed at its physical location. The result contains no symlinks.
version (linux)
string resolvePhysicalPath(string logical,
	scope void delegate(PlannedSandboxSymlink) onSymlink)
{
	string current; // physical path so far; "" is the root
	auto remaining = pathComponents(logical);
	while (remaining.length)
	{
		auto component = remaining[0];
		remaining = remaining[1 .. $];
		if (component == ".")
			continue;
		if (component == "..")
		{
			auto slash = current.lastIndexOf('/');
			current = slash <= 0 ? "" : current[0 .. slash];
			continue;
		}
		auto candidate = current ~ "/" ~ component;
		if (isSymlink(candidate))
		{
			auto target = readLink(candidate);
			onSymlink(PlannedSandboxSymlink(candidate, target));
			remaining = pathComponents(target) ~ remaining;
			if (target.startsWith("/"))
				current = "";
		}
		else
			current = candidate;
	}
	return current.length > 0 ? current : "/";
}

/// Whether the topmost mount containing `location` already shows the host
/// symlink there. `mounts` is sorted parents-first, and every mount
/// containing `location` is one of its ancestors, so the last match is the
/// topmost.
version (linux)
private bool isExposedByHostMount(const PlannedSandboxMount[] mounts, string location)
{
	const(PlannedSandboxMount)* topmost;
	foreach (ref mount; mounts)
		if (isStrictlyInside(location, mount.destination))
			topmost = &mount;
	if (topmost is null)
		return false;
	final switch (topmost.mode)
	{
		case PathMode.ro:
		case PathMode.rw:
		case PathMode.always_rw:
		case PathMode.dev:
			return true;
		case PathMode.tmpfs:
		case PathMode.empty_dir:
			return false;
		case PathMode.empty_file:
			throw new Exception(format("sandbox symlink %s cannot be recreated "
				~ "inside %s mount %s (origins %s)", location, topmost.mode,
				topmost.destination, describeOrigins(topmost.origins)));
	}
}

version (linux)
private bool isHostContent(PathMode mode)
{
	return mode == PathMode.ro || mode == PathMode.rw
		|| mode == PathMode.always_rw || mode == PathMode.dev;
}

version (linux)
package(cydo.runtime.launch) bool isStrictlyInside(string path, string ancestor)
{
	return ancestor == "/"
		? path != "/" && path.startsWith("/")
		: path.startsWith(ancestor ~ "/");
}

version (linux)
private SandboxPathOrigin[] viewOrigins(const ref SandboxPathView view)
{
	SandboxPathOrigin[] origins;
	if (!view.declaration.isNull)
		origins ~= view.declaration.get.origin;
	if (!view.requirement.isNull)
		origins ~= view.requirement.get.origin;
	if (!view.taskReadOnlyBy.isNull)
		origins ~= view.taskReadOnlyBy.get;
	if (!view.finalReadOnlyBy.isNull)
		origins ~= view.finalReadOnlyBy.get;
	return origins;
}

version (linux)
private void sortAndDeduplicateOrigins(ref SandboxPathOrigin[] origins)
{
	origins.sort!originLess;
	size_t retained;
	foreach (origin; origins)
		if (retained == 0 || !sameOrigin(origins[retained - 1], origin))
			origins[retained++] = origin;
	origins.length = retained;
}

version (linux)
private bool originLess(SandboxPathOrigin left, SandboxPathOrigin right)
{
	if (left.kind != right.kind)
		return cast(int) left.kind < cast(int) right.kind;
	if (left.scope_ != right.scope_)
		return left.scope_ < right.scope_;
	return left.detail < right.detail;
}

version (linux)
private bool sameOrigin(SandboxPathOrigin left, SandboxPathOrigin right)
{
	return left.kind == right.kind && left.scope_ == right.scope_
		&& left.detail == right.detail;
}

version (linux)
private string describeOrigins(const SandboxPathOrigin[] origins)
{
	string[] descriptions;
	foreach (origin; origins)
		descriptions ~= format("%s(scope=%s, detail=%s)", origin.kind,
			origin.scope_, origin.detail);
	return "[" ~ descriptions.join(", ") ~ "]";
}

version (linux)
string[] pathComponents(string path)
{
	string[] result;
	foreach (component; path.pathSplitter)
		if (component != "/")
			result ~= component;
	return result;
}

package(cydo) void renderResolvedEnv(ref string[string] env, const string[string] prepared = null)
{
	auto hostEnv = processEnvironmentSnapshot();
	version (Windows)
	{
		validateProcessEnvironment(env);
		validateProcessEnvironment(prepared);
	}
	string[string] expandedEnv;
	foreach (k, v; env)
	{
		try
			if (auto value = processEnvironmentKey(prepared, k) in prepared)
				expandedEnv[k] = *value;
			else
				expandedEnv[k] = renderSandboxEnvValue(v, hostEnv);
		catch (Exception e)
			throw new Exception("sandbox.env." ~ k ~ ": " ~ e.msg, __FILE__, __LINE__, e);
	}
	env = expandedEnv;
}

void resolveGitIdentity(ref ResolvedSandbox result, string agentGitName, string agentGitEmail,
	GitIdentityConfig globalGit, GitIdentityConfig agentTypeGit,
	GitIdentityConfig workspaceGit)
{
	bool agentIdentity;
	overrideBool(agentIdentity, globalGit.agent_identity);
	overrideBool(agentIdentity, agentTypeGit.agent_identity);
	overrideBool(agentIdentity, workspaceGit.agent_identity);
	result.gitName = agentIdentity ? agentGitName : null;
	result.gitEmail = agentIdentity ? agentGitEmail : null;
	if (globalGit.name.length > 0)
		result.gitName = globalGit.name;
	if (globalGit.email.length > 0)
		result.gitEmail = globalGit.email;
	if (agentTypeGit.name.length > 0)
		result.gitName = agentTypeGit.name;
	if (agentTypeGit.email.length > 0)
		result.gitEmail = agentTypeGit.email;
	if (workspaceGit.name.length > 0)
		result.gitName = workspaceGit.name;
	if (workspaceGit.email.length > 0)
		result.gitEmail = workspaceGit.email;
}

package(cydo) void resolveIsolationFlags(ref ResolvedSandbox result, const SandboxConfig global,
	const SandboxConfig agentTypeConfig, const SandboxConfig workspace, TaskIsolationOverrides isolation)
{
	static foreach (field; ["isolate_filesystem", "isolate_processes", "isolate_environment"])
	{
		__traits(getMember, result, field) = true;
		overrideBool(__traits(getMember, result, field), __traits(getMember, global, field));
		overrideBool(__traits(getMember, result, field), __traits(getMember, agentTypeConfig, field));
		overrideBool(__traits(getMember, result, field), __traits(getMember, workspace, field));
		if (!__traits(getMember, isolation, field).isNull)
			__traits(getMember, result, field) = __traits(getMember, isolation, field).get;
	}
}

void resolveIsolationFlags(ref ResolvedSandbox result, const SandboxConfig global,
	const SandboxConfig workspace)
{
	result.isolate_filesystem = true;
	result.isolate_processes = true;
	result.isolate_environment = true;
	overrideBool(result.isolate_filesystem, global.isolate_filesystem);
	overrideBool(result.isolate_filesystem, workspace.isolate_filesystem);
	overrideBool(result.isolate_processes, global.isolate_processes);
	overrideBool(result.isolate_processes, workspace.isolate_processes);
	overrideBool(result.isolate_environment, global.isolate_environment);
	overrideBool(result.isolate_environment, workspace.isolate_environment);
}

package(cydo) void validateSandboxIsolation(const SandboxConfig global, const SandboxConfig agentTypeConfig,
	const SandboxConfig workspace, TaskIsolationOverrides isolation, string agentKey, string workspaceKey,
	Platform platform = currentPlatform, bool usesEnvironment = true)
{
	ResolvedSandbox result;
	resolveIsolationFlags(result, global, agentTypeConfig, workspace, isolation);
	enum isolationFeatures = [Feature.isolateFilesystem, Feature.isolateProcesses, Feature.isolateEnvironment];
	static foreach (index, field; ["isolate_filesystem", "isolate_processes", "isolate_environment"])
	{
		if (__traits(getMember, result, field) && (field != "isolate_environment" || usesEnvironment))
		{
			auto source = "sandbox";
			if (__traits(getMember, agentTypeConfig, field).set)
				source = agentKey;
			if (__traits(getMember, workspace, field).set)
				source = workspaceKey;
			if (!__traits(getMember, isolation, field).isNull)
				source = "Task override";
			requireFeature(isolationFeatures[index], source ~ "." ~ field, platform);
		}
	}
}

/// Override dest with source value if source was explicitly set in config.
void overrideBool(ref bool dest, SetInfo!bool source)
{
	if (source.set)
		dest = source.value;
}

private final class SandboxEnvRender : Render
{
	private string home;

	this(TemplateNode root, string home)
	{
		super(root);
		this.home = home;
	}

	alias visit = Render.visit;

	override void visit(RawNode node)
	{
		super.visit(new RawNode(node.pos, expandAllTildes(node.raw, home)));
	}
}

package(cydo) string renderSandboxEnvValue(string raw, const string[string] hostEnv)
{
	auto home = hostEnv.get(processEnvironmentKey(hostEnv, nativeProfileHomeVariable), "");
	if (!raw.canFind("{{"))
		return expandAllTildes(raw, home);

	import uninode.node : UniNode;

	import cydo.foundation.text.template_functions : createTemplateRenderer, loadTemplate, TemplateHelpers;

	UniNode[string] envMap;
	foreach (k, v; hostEnv)
		envMap[k] = UniNode(v);
	version (Windows)
		if (auto value = processEnvironmentKey(hostEnv, "PATH") in hostEnv)
			envMap["PATH"] = UniNode(*value);

	UniNode[string] data;
	data["env"] = UniNode(envMap);

	auto renderer = createTemplateRenderer!SandboxEnvRender(loadTemplate(raw), TemplateHelpers.fileReading, home);
	return renderer.render(UniNode(data));
}

unittest // Sandbox environment templates expose numeric helpers.
{
	assert(renderSandboxEnvValue("{{ env.PREFIX }}{{ min(5, 2) }}", ["PREFIX": "value-"]) == "value-2");
}

unittest // File contents can be piped through trim.
{
	import std.file : mkdir, rmdirRecurse, write;
	import std.path : buildPath;
	import std.uuid : randomUUID;

	auto scratch = TestDir("sv");
	auto root = scratch.path;
	auto path = buildPath(root, "value");
	write(path, " \t sandbox value \r\n");

	assert(renderSandboxEnvValue("{{ read_file(env.VALUE_FILE) | trim }}",
		["VALUE_FILE" : path]) == "sandbox value");
}

unittest // Expand literal text while preserving expression paths and results.
{
	import std.file : mkdir, rmdirRecurse, write;
	import std.path : buildPath;
	import std.uuid : randomUUID;

	auto scratch = TestDir("sv");
	auto root = scratch.path;
	auto home = buildPath(root, `h"o\me{{x}}`);
	mkdir(home);

	auto env = ScopedEnv(["HOME": home]);

	enum fileContents = "~leading literal~/segment\n";
	write(buildPath(home, "credential"), fileContents);
	mkdir(buildPath(root, "~"));
	write(buildPath(root, "~", "k"), " absolute path\n");

	auto hostEnv = ["HOME": home, "VALUE": "~/from-env", "CREDENTIALS_DIRECTORY": home];
	assert(renderSandboxEnvValue(`{{ read_file("~/credential") }}`, hostEnv) == fileContents);
	assert(renderSandboxEnvValue("{{ env.VALUE }}", hostEnv) == "~/from-env");
	assert(renderSandboxEnvValue("~/bin", hostEnv) == home ~ "/bin");
	assert(renderSandboxEnvValue("/usr/bin:~/bin", hostEnv) == "/usr/bin:" ~ home ~ "/bin");
	assert(renderSandboxEnvValue("{{ env.HOME }}/cfg:~/bin", hostEnv)
		== home ~ "/cfg:" ~ home ~ "/bin");
	assert(renderSandboxEnvValue(`{{ read_file("` ~ root ~ `/~/k") | trim }}`, hostEnv)
		== "absolute path");
	assert(renderSandboxEnvValue(`{{ read_file(env.CREDENTIALS_DIRECTORY ~ "/credential") | trim }}`,
		hostEnv) == "~leading literal~/segment");
	assert(renderSandboxEnvValue(`{{ "~/lit" }}`, hostEnv) == "~/lit");
	assert(renderSandboxEnvValue("~/a:{{ env.VALUE }}:~/b", hostEnv)
		== home ~ "/a:~/from-env:" ~ home ~ "/b");
	assert(renderSandboxEnvValue(`{# ~/c #}~/x{{ "" }}`, hostEnv) == home ~ "/x");
	assert(renderSandboxEnvValue(`{% if true -%}  ~/ws{{ "" }}{%- endif %}`, hostEnv)
		== home ~ "/ws");
}

unittest // Literal tildes stay intact when HOME is unset.
{
	assert(renderSandboxEnvValue("~/bin", null) == "~/bin");
	assert(renderSandboxEnvValue("{{ env.VALUE }}:~/bin", ["VALUE": "x"]) == "x:~/bin");
}

unittest // trim also works as a function call.
{
	assert(renderSandboxEnvValue("{{ trim('  sandbox value  ') }}", null)
		== "sandbox value");
}

unittest // trim accepts Jinja2's operand name as a keyword argument.
{
	assert(renderSandboxEnvValue(`{{ trim(value="  x  ") }}`, null) == "x");
}

unittest // Line prefixes are literal in sandbox environment templates.
{
	assert(renderSandboxEnvValue(
		"# {{ env.VALUE }} #\n## text ##\n$$ text $$\n$$$ text $$$",
		["VALUE": "rendered"])
		== "# rendered #\n## text ##\n$$ text $$\n$$$ text $$$");
}

unittest // Reading a missing file fails template rendering.
{
	import core.stdc.errno : ENOENT;
	import std.exception : collectException;
	import std.file : FileException;
	import std.path : buildPath;
	import cydo.foundation.text.template_functions : PromptConfigException;

	auto scratch = TestDir("sv");
	auto root = scratch.path;
	auto path = buildPath(root, "missing");

	auto error = collectException!PromptConfigException(
		renderSandboxEnvValue("{{ read_file(env.VALUE_FILE) }}", ["VALUE_FILE" : path]));
	assert(error !is null);
	auto cause = cast(FileException) error.next;
	assert(cause !is null && cause.errno == ENOENT && error.msg.canFind(path), error.msg);
}

unittest // read_file requires an absolute path.
{
	import std.exception : collectException;
	import std.file : getcwd, mkdir, rmdirRecurse, write;
	import std.path : buildPath, relativePath;
	import std.uuid : randomUUID;

	auto scratch = TestDir("sv");
	auto root = scratch.path;
	auto path = buildPath(root, "value");
	write(path, "sandbox value");

	auto relative = relativePath(path, getcwd());
	auto error = collectException(
		renderSandboxEnvValue("{{ read_file(env.VALUE_FILE) }}", ["VALUE_FILE" : relative]));
	assert(error !is null);
	assert(error.msg == format(
		"read_file(\"%s\"): the path must be absolute or start with ~", relative), error.msg);
}

version (linux) unittest
{
	import std.file : exists, mkdirRecurse, rmdirRecurse, symlink;
	import std.path : buildPath;

	auto scratch = TestDir("sv");
	auto root = realPath(scratch.path);
	auto wsRoot = buildPath(root, "workspace");
	auto wsLink = buildPath(root, "workspace-link");
	auto projectDir = buildPath(wsRoot, "project");

	mkdirRecurse(projectDir);
	symlink(wsRoot, wsLink);

	SandboxConfig workspace;
	// Config preserves its written spelling, while task defaults use the
	// canonical workspace/project identities.
	workspace.paths = [wsLink : PathMode.tmpfs];

	AgentSandboxConfig agent;
	agent.configureSandbox = (ref SandboxPaths paths, ref string[string] env, ref EnvironmentEntry[] driverEnv) {};
	agent.agentName = "test-agent";
	agent.workspaceName = "test-workspace";
	auto taskSandbox = resolveSandbox(SandboxConfig.init, SandboxConfig.init,
		workspace, agent, projectDir, wsRoot);
	assert(taskSandbox.paths.exact(wsRoot).get.effectiveMode == PathMode.ro);
	assert(taskSandbox.paths.exact(projectDir).get.effectiveMode == PathMode.rw);
	assert(taskSandbox.paths.exact(wsLink).get.effectiveMode == PathMode.tmpfs);

	auto discoverySandbox = resolveSandboxForDiscovery(SandboxConfig.init,
		workspace, wsRoot, "test-workspace");
	// Discovery uses the canonical workspace root (ro) while the configured
	// symlink spelling keeps its written mode.
	assert(discoverySandbox.paths.exact(wsRoot).get.effectiveMode == PathMode.ro);
	assert(discoverySandbox.paths.exact(wsLink).get.effectiveMode == PathMode.tmpfs);
}

version (linux) unittest
{
	import std.file : exists, mkdirRecurse, rmdirRecurse;
	import std.path : buildPath;

	auto scratch = TestDir("sv");
	auto root = scratch.path;
	auto wsRoot = buildPath(root, "workspace");
	auto projectDir = buildPath(wsRoot, "project");
	auto globalDir = buildPath(root, "global");
	auto agentTypeDir = buildPath(root, "agent-type");
	auto workspaceDir = buildPath(root, "workspace-layer");
	auto agentStateDir = buildPath(root, "agent-state");

	foreach (path; [projectDir, globalDir, agentTypeDir, workspaceDir, agentStateDir])
		mkdirRecurse(path);

	SandboxConfig global;
	global.paths[globalDir] = PathMode.rw;
	global.env["GLOBAL_ONLY"] = "global";
	global.env["MERGED"] = "global";
	global.git.name = "Global Name";
	global.git.email = "global@example.com";

	SandboxConfig agentTypeConfig;
	agentTypeConfig.paths[agentTypeDir] = PathMode.rw;
	agentTypeConfig.env["AGENT_ONLY"] = "agent";
	agentTypeConfig.env["MERGED"] = "agent";
	agentTypeConfig.git.name = "Agent Type Name";

	SandboxConfig workspace;
	workspace.paths[workspaceDir] = PathMode.rw;
	workspace.env["WORKSPACE_ONLY"] = "workspace";
	workspace.env["MERGED"] = "workspace";
	workspace.git.email = "workspace@example.com";

	bool configureCalled;
	AgentSandboxConfig agent;
	agent.configureSandbox = (ref SandboxPaths paths, ref string[string] env, ref EnvironmentEntry[] driverEnv) {
		configureCalled = true;
		assert(env["GLOBAL_ONLY"] == "global");
		assert(env["AGENT_ONLY"] == "agent");
		assert(env["WORKSPACE_ONLY"] == "workspace");
		assert(env["MERGED"] == "workspace");
		assert(paths.exact(wsRoot).get.effectiveMode == PathMode.ro);
		assert(paths.exact(projectDir).get.effectiveMode == PathMode.ro);
		assert(paths.exact(globalDir).get.effectiveMode == PathMode.ro);
		assert(paths.exact(agentTypeDir).get.effectiveMode == PathMode.ro);
		assert(paths.exact(workspaceDir).get.effectiveMode == PathMode.ro);
		paths.require(agentStateDir, PathAccess.rw,
			SandboxPathOrigin(SandboxPathOriginKind.agentRequirement, "test-agent",
				"agent state"));
		env["AGENT_ADDED"] = "present";
	};
	agent.gitName = "Agent Default Name";
	agent.gitEmail = "agent@example.com";
	agent.agentName = "test-agent";
	agent.workspaceName = "test-workspace";

	auto resolved = resolveSandbox(global, agentTypeConfig, workspace, agent,
		projectDir, wsRoot, true);
	assert(configureCalled);
	assert(resolved.paths.exact(wsRoot).get.effectiveMode == PathMode.ro);
	assert(resolved.paths.exact(projectDir).get.effectiveMode == PathMode.ro);
	assert(resolved.paths.exact(globalDir).get.effectiveMode == PathMode.ro);
	assert(resolved.paths.exact(agentTypeDir).get.effectiveMode == PathMode.ro);
	assert(resolved.paths.exact(workspaceDir).get.effectiveMode == PathMode.ro);
	assert(resolved.paths.exact(agentStateDir).get.effectiveMode == PathMode.rw);
	assert(resolved.env["AGENT_ADDED"] == "present");
	assert(resolved.gitName == "Agent Type Name");
	assert(resolved.gitEmail == "workspace@example.com");
}

unittest // The resolver renders environment values added by the driver.
{
	auto scratch = TestDir("sandbox-driver-env");
	auto home = ScopedEnv(["HOME": scratch.path]);
	auto agent = AgentSandboxConfig(configureSandbox: (ref SandboxPaths paths, ref string[string] env, ref EnvironmentEntry[] driverEnv) {
		env["ADDED_TILDE"] = "~/bin";
		env["ADDED_TEMPLATE"] = "{{ env.HOME }}/t";
	});
	auto resolved = resolveSandbox(SandboxConfig.init, SandboxConfig.init, SandboxConfig.init, agent, "");
	assert(resolved.env["ADDED_TILDE"] == scratch.path ~ "/bin");
	assert(resolved.env["ADDED_TEMPLATE"] == scratch.path ~ "/t");
}

unittest // The resolver skips configured expressions replaced or shadowed by the driver.
{
	auto scratch = TestDir("sandbox-overridden-env");
	auto home = ScopedEnv(["HOME": scratch.path]);
	auto forced = `{{ read_file("` ~ buildPath(scratch.path, "missing") ~ `") }}`;
	enum kept = "{{ env.HOME }}/k";
	auto global = SandboxConfig(env: ["FORCED": forced, "SHADOWED": forced, "KEPT": kept]);
	auto agent = AgentSandboxConfig(configureSandbox: (ref SandboxPaths paths, ref string[string] env, ref EnvironmentEntry[] driverEnv) {
		assert(env["FORCED"] == forced && env["KEPT"] == kept);
		env["FORCED"] = "0";
		driverEnv ~= EnvironmentEntry("SHADOWED", "fixed");
	});
	auto resolved = resolveSandbox(global, SandboxConfig.init, SandboxConfig.init, agent, "");
	assert(resolved.env["FORCED"] == "0");
	assert("SHADOWED" !in resolved.env);
	assert(resolved.driverEnv == [EnvironmentEntry("SHADOWED", "fixed")]);
	assert(resolved.env["KEPT"] == scratch.path ~ "/k");
}

unittest // The default leaves Git's name and email unset.
{
	ResolvedSandbox resolved;
	resolveGitIdentity(resolved, "Driver Name", "driver@example.com",
		GitIdentityConfig.init, GitIdentityConfig.init, GitIdentityConfig.init);
	assert(resolved.gitName.length == 0);
	assert(resolved.gitEmail.length == 0);
}

unittest // A knob-only Git config can opt in or out at each layer.
{
	import cydo.runtime.config.yaml : loadConfigYaml, parseConfigNode;

	enum path = "config.yaml";
	auto optIn = parseConfigNode!SandboxConfig(
		loadConfigYaml("git:\n  agent_identity: true\n", path), path).git;
	auto optOut = parseConfigNode!SandboxConfig(
		loadConfigYaml("git:\n  agent_identity: false\n", path), path).git;
	auto unset = GitIdentityConfig.init;

	void check(GitIdentityConfig global, GitIdentityConfig agent, GitIdentityConfig workspace,
		string expectedName, string expectedEmail)
	{
		ResolvedSandbox resolved;
		resolveGitIdentity(resolved, "Driver Name", "driver@example.com", global, agent, workspace);
		assert(resolved.gitName == expectedName);
		assert(resolved.gitEmail == expectedEmail);
	}

	check(optIn, unset, unset, "Driver Name", "driver@example.com");
	check(optIn, optOut, unset, "", "");
	check(optIn, optOut, optIn, "Driver Name", "driver@example.com");
	check(unset, optIn, optOut, "", "");
}

unittest // An explicit field overrides either base without changing the other field.
{
	foreach (useDriverIdentity; [false, true])
	{
		GitIdentityConfig global;
		global.agent_identity = SetInfo!bool(useDriverIdentity);

		GitIdentityConfig workspace;
		workspace.name = "Configured Name";
		ResolvedSandbox resolved;
		resolveGitIdentity(resolved, "Driver Name", "driver@example.com",
			global, GitIdentityConfig.init, workspace);
		assert(resolved.gitName == "Configured Name");
		assert(resolved.gitEmail == (useDriverIdentity ? "driver@example.com" : ""));

		workspace = GitIdentityConfig.init;
		workspace.email = "configured@example.com";
		resolveGitIdentity(resolved, "Driver Name", "driver@example.com",
			global, GitIdentityConfig.init, workspace);
		assert(resolved.gitName == (useDriverIdentity ? "Driver Name" : ""));
		assert(resolved.gitEmail == "configured@example.com");
	}
}

version (linux) unittest
{
	import std.file : exists, mkdirRecurse, rmdirRecurse;
	import std.path : buildPath;

	auto scratch = TestDir("sv");
	auto root = scratch.path;
	auto sharedPath = buildPath(root, "shared");
	auto agentOnlyPath = buildPath(root, "selected-agent-only");
	mkdirRecurse(sharedPath);
	mkdirRecurse(agentOnlyPath);

	SandboxConfig global;
	SandboxConfig configuredAgent;
	SandboxConfig workspace;
	configuredAgent.paths[agentOnlyPath] = PathMode.rw;
	auto globalAlias = root ~ "/./shared";
	auto agentAlias = root ~ "//shared";
	auto workspaceAlias = root ~ "//./shared";

	AgentSandboxConfig agent;
	agent.configureSandbox = (ref SandboxPaths paths, ref string[string] env, ref EnvironmentEntry[] driverEnv) {};
	agent.agentName = "selected-agent";
	agent.workspaceName = "selected-workspace";

	global.isolate_filesystem = SetInfo!bool(false);
	auto builtin = resolveSandbox(global, configuredAgent, workspace, agent,
		sharedPath, sharedPath);
	auto builtinView = builtin.paths.exact(sharedPath).get;
	assert(!builtin.isolate_filesystem);
	assert(builtinView.effectiveMode == PathMode.rw);
	assert(builtinView.declaration.get.mode == PathMode.rw);
	assert(builtinView.declaration.get.origin.kind
		== SandboxPathOriginKind.builtinDefault);
	assert(builtinView.declaration.get.origin.scope_ == "project");
	assert(builtinView.declaration.get.origin.detail == "project default");
	assert(!builtin.paths.exact(agentOnlyPath).isNull);

	global.paths[globalAlias] = PathMode.ro;
	global.isolate_filesystem = SetInfo!bool(false);
	auto globalResolved = resolveSandbox(global, configuredAgent, workspace, agent,
		sharedPath, sharedPath);
	auto globalView = globalResolved.paths.exact(sharedPath).get;
	assert(!globalResolved.isolate_filesystem);
	assert(globalView.effectiveMode == PathMode.ro);
	assert(globalView.declaration.get.mode == PathMode.ro);
	assert(globalView.declaration.get.origin.kind
		== SandboxPathOriginKind.globalConfig);
	assert(globalView.declaration.get.origin.scope_ == "global");
	assert(globalView.declaration.get.origin.detail
		== "sandbox.paths (" ~ globalAlias ~ ")");

	configuredAgent.paths[agentAlias] = PathMode.always_rw;
	global.isolate_filesystem = SetInfo!bool(false);
	auto agentResolved = resolveSandbox(global, configuredAgent, workspace, agent,
		sharedPath, sharedPath);
	auto agentView = agentResolved.paths.exact(sharedPath).get;
	assert(!agentResolved.isolate_filesystem);
	assert(agentView.effectiveMode == PathMode.always_rw);
	assert(agentView.declaration.get.mode == PathMode.always_rw);
	assert(agentView.declaration.get.origin.kind
		== SandboxPathOriginKind.agentConfig);
	assert(agentView.declaration.get.origin.scope_ == "selected-agent");
	assert(agentView.declaration.get.origin.detail
		== "sandbox.paths (" ~ agentAlias ~ ")");

	workspace.paths[workspaceAlias] = PathMode.rw;
	agent.configureSandbox = (ref SandboxPaths paths, ref string[string] env, ref EnvironmentEntry[] driverEnv) {
		auto beforeRequirement = paths.exact(sharedPath).get;
		assert(beforeRequirement.declaration.get.mode == PathMode.rw);
		assert(beforeRequirement.declaration.get.origin.kind
			== SandboxPathOriginKind.workspaceConfig);
		assert(beforeRequirement.declaration.get.origin.scope_ == "selected-workspace");
		assert(beforeRequirement.declaration.get.origin.detail
			== "sandbox.paths (" ~ workspaceAlias ~ ")");
		assert(beforeRequirement.effectiveMode == PathMode.ro);
		paths.require(sharedPath, PathAccess.rw,
			SandboxPathOrigin(SandboxPathOriginKind.agentRequirement, "selected-agent",
				"restores required write access"));
	};
	global.isolate_filesystem = SetInfo!bool(false);
	auto resolved = resolveSandbox(global, configuredAgent, workspace, agent,
		sharedPath, sharedPath, true);
	auto view = resolved.paths.exact(sharedPath).get;
	assert(!resolved.isolate_filesystem);
	assert(view.effectiveMode == PathMode.rw);
	assert(view.declaration.get.mode == PathMode.rw);
	assert(view.declaration.get.origin.kind == SandboxPathOriginKind.workspaceConfig);
	assert(view.declaration.get.origin.scope_ == "selected-workspace");
	assert(view.declaration.get.origin.detail == "sandbox.paths (" ~ workspaceAlias ~ ")");

	auto discoveryKey = root;
	auto discoveryGlobalAlias = root ~ "/.";
	auto discoveryWorkspaceAlias = root ~ "//.";
	auto cydoDir = cydoBinaryDir();
	auto builtinDiscovery = resolveSandboxForDiscovery(SandboxConfig.init,
		SandboxConfig.init, discoveryKey, "discovery-workspace");
	auto builtinDiscoveryView = builtinDiscovery.paths.exact(discoveryKey).get;
	assert(builtinDiscoveryView.effectiveMode == PathMode.ro);
	assert(builtinDiscoveryView.declaration.get.mode == PathMode.ro);
	assert(builtinDiscoveryView.declaration.get.origin.kind
		== SandboxPathOriginKind.builtinDefault);
	assert(builtinDiscoveryView.declaration.get.origin.scope_ == "workspace-root");
	assert(builtinDiscoveryView.declaration.get.origin.detail
		== "discovery workspace root default");
	assert(builtinDiscovery.paths.exact(agentOnlyPath).isNull);

	SandboxConfig discoveryGlobal;
	discoveryGlobal.paths[discoveryGlobalAlias] = PathMode.rw;
	auto globalDiscovery = resolveSandboxForDiscovery(discoveryGlobal, SandboxConfig.init,
		discoveryKey, "discovery-workspace");
	auto globalDiscoveryView = globalDiscovery.paths.exact(discoveryKey).get;
	assert(globalDiscoveryView.effectiveMode == PathMode.ro);
	assert(globalDiscoveryView.declaration.get.mode == PathMode.rw);
	assert(globalDiscoveryView.declaration.get.origin.kind
		== SandboxPathOriginKind.globalConfig);
	assert(globalDiscoveryView.declaration.get.origin.scope_ == "global");
	assert(globalDiscoveryView.declaration.get.origin.detail
		== "sandbox.paths (" ~ discoveryGlobalAlias ~ ")");
	assert(globalDiscovery.paths.exact(agentOnlyPath).isNull);

	SandboxConfig discoveryWorkspace;
	discoveryWorkspace.paths[discoveryWorkspaceAlias] = PathMode.always_rw;
	auto discovery = resolveSandboxForDiscovery(discoveryGlobal, discoveryWorkspace,
		discoveryKey, "discovery-workspace");
	auto discoveryView = discovery.paths.exact(discoveryKey).get;
	assert(discoveryView.effectiveMode == PathMode.ro);
	assert(discoveryView.declaration.get.mode == PathMode.always_rw);
	assert(discoveryView.declaration.get.origin.kind
		== SandboxPathOriginKind.workspaceConfig);
	assert(discoveryView.declaration.get.origin.scope_ == "discovery-workspace");
	assert(discoveryView.declaration.get.origin.detail
		== "sandbox.paths (" ~ discoveryWorkspaceAlias ~ ")");
	assert(discovery.paths.exact(agentOnlyPath).isNull);
	// Check the real executable directory when process isolation is disabled.
	SandboxConfig discoveryWithoutPidNamespace;
	discoveryWithoutPidNamespace.isolate_processes = SetInfo!bool(false);
	auto withoutPidNamespace = resolveSandboxForDiscovery(discoveryWithoutPidNamespace,
		SandboxConfig.init, discoveryKey, "discovery-workspace");
	assert(withoutPidNamespace.isolate_filesystem);
	assert(!withoutPidNamespace.isolate_processes);
	assert(withoutPidNamespace.paths.exact(cydoDir).get.requirement.get.access == PathAccess.ro);

	discoveryWithoutPidNamespace.paths[dirName(cydoDir)] = PathMode.always_rw;
	auto ancestorDiscovery = resolveSandboxForDiscovery(discoveryWithoutPidNamespace,
		SandboxConfig.init, discoveryKey, "discovery-workspace");
	assert(ancestorDiscovery.paths.exact(dirName(cydoDir)).get.effectiveMode == PathMode.ro);
	assert(ancestorDiscovery.paths.exact(cydoDir).isNull);

	SandboxConfig maskedWorkspace;
	maskedWorkspace.paths[cydoDir] = PathMode.tmpfs;
	auto maskedDiscovery = resolveSandboxForDiscovery(SandboxConfig.init,
		maskedWorkspace, root, "discovery-workspace");
	assert(maskedDiscovery.paths.exact(cydoDir).get.effectiveMode == PathMode.ro);
	assert(maskedDiscovery.paths.exact(agentOnlyPath).isNull);
}

version (linux) unittest // Project discovery stays outside the agent memory scope.
{
	import configy.attributes : SetInfo;
	import cydo.runtime.config : MemorySize;

	SandboxConfig global, workspace;
	global.limits.memory.max = SetInfo!MemorySize(MemorySize.fromString("8G"), true);
	workspace.limits.memory.high = SetInfo!MemorySize(MemorySize.fromString("6G"), true);
	assert(resolveSandboxForDiscovery(global, workspace, "/tmp", "discovery-workspace")
		.agentScope.isNull);
}

version (linux) unittest
{
	import std.exception : assertThrown;
	import std.file : mkdirRecurse, rmdirRecurse, symlink;
	import std.path : buildPath;
	import cydo.runtime.launch.sandbox_paths : SandboxPathOriginKind;

	auto scratch = TestDir("sv");
	auto root = realPath(scratch.path);

	// ws/.cydo/tasks is an absolute symlink whose target spelling traverses
	// another (relative) symlink, mirroring a tasks directory relocated to
	// another volume that is itself reached through a symlink.
	auto wsRoot = buildPath(root, "ws");
	auto movedTasks = buildPath(root, "moved", "tasks");
	auto taskDir = buildPath(movedTasks, "1");
	auto hop = buildPath(root, "hop"); // hop → moved
	auto tasksLink = buildPath(wsRoot, ".cydo", "tasks"); // → hop/tasks
	mkdirRecurse(buildPath(wsRoot, ".cydo"));
	mkdirRecurse(taskDir);
	symlink("moved", hop);
	symlink(buildPath(hop, "tasks"), tasksLink);
	auto logicalTaskDir = buildPath(tasksLink, "1");
	auto hopSymlink = PlannedSandboxSymlink(hop, "moved");
	auto tasksSymlink = PlannedSandboxSymlink(tasksLink, buildPath(hop, "tasks"));

	auto providerOrigin = planTestOrigin(SandboxPathOriginKind.builtinDefault,
		"symlink-provider", wsRoot);
	auto taskOrigin = planTestOrigin(SandboxPathOriginKind.launchRequirement,
		"symlink-task", logicalTaskDir);

	// Mounts land at the physical path. Symlinks a host-content mount already
	// exposes are not recreated; the others are, so the logical spelling
	// resolves inside the sandbox as it does on the host.
	SandboxPaths providerVisible;
	providerVisible.set(wsRoot, PathMode.ro, providerOrigin);
	providerVisible.set(logicalTaskDir, PathMode.rw, taskOrigin);
	auto providerVisiblePlan = planMounts(providerVisible, null, null);
	assert(providerVisiblePlan.mounts.length == 2);
	auto taskMount = providerVisiblePlan.mounts[planMountIndex(
		providerVisiblePlan.mounts, taskDir)];
	assert(taskMount.source == taskDir);
	assert(taskMount.mode == PathMode.rw);
	assert(providerVisiblePlan.symlinks == [hopSymlink]);

	SandboxPaths uncoveredPaths;
	uncoveredPaths.set(logicalTaskDir, PathMode.rw, taskOrigin);
	auto uncoveredPlan = planMounts(uncoveredPaths, null, null);
	assert(uncoveredPlan.mounts.length == 1);
	assert(uncoveredPlan.mounts[0].source == taskDir);
	assert(uncoveredPlan.mounts[0].destination == taskDir);
	assert(uncoveredPlan.symlinks == [hopSymlink, tasksSymlink]);

	// Built-in host mounts expose symlinks like registry mounts do.
	SandboxPaths builtinVisible;
	builtinVisible.set(logicalTaskDir, PathMode.rw, taskOrigin);
	auto builtinVisiblePlan = planMounts(builtinVisible, [wsRoot: PathMode.ro], null);
	assert(builtinVisiblePlan.mounts.length == 2);
	assert(builtinVisiblePlan.mounts[planMountIndex(builtinVisiblePlan.mounts,
		wsRoot)].origins[0].kind == SandboxPathOriginKind.builtinDefault);
	assert(builtinVisiblePlan.symlinks == [hopSymlink]);

	// A registry path at a built-in's destination replaces the built-in.
	auto builtinReplacedPlan = planMounts(providerVisible,
		[wsRoot: PathMode.rw], null);
	auto replacedMount = builtinReplacedPlan.mounts[planMountIndex(
		builtinReplacedPlan.mounts, wsRoot)];
	assert(replacedMount.mode == PathMode.ro);
	assertPlanOriginsEqual(replacedMount.origins, [providerOrigin]);

	// The root mount strictly contains every symlink.
	SandboxPaths rootVisible;
	rootVisible.set("/", PathMode.ro, providerOrigin);
	rootVisible.set(logicalTaskDir, PathMode.rw, taskOrigin);
	auto rootVisiblePlan = planMounts(rootVisible, null, null);
	assert(rootVisiblePlan.mounts.length == 2);
	assert(rootVisiblePlan.symlinks.length == 0);

	// A tmpfs mask applies to the physical path, and the symlinks under the
	// tmpfs are recreated inside it.
	SandboxPaths masked;
	masked.set(wsRoot, PathMode.tmpfs, providerOrigin);
	masked.set(logicalTaskDir, PathMode.ro, taskOrigin);
	auto maskedPlan = planMounts(masked, null, null);
	assert(maskedPlan.mounts[planMountIndex(maskedPlan.mounts, wsRoot)].mode
		== PathMode.tmpfs);
	assert(maskedPlan.symlinks == [hopSymlink, tasksSymlink]);

	// An empty_dir also recreates symlinks before being remounted read-only.
	SandboxPaths emptied;
	emptied.set(wsRoot, PathMode.empty_dir, providerOrigin);
	emptied.set(logicalTaskDir, PathMode.ro, taskOrigin);
	auto emptiedPlan = planMounts(emptied, null, null);
	assert(emptiedPlan.mounts[planMountIndex(emptiedPlan.mounts, wsRoot)].mode
		== PathMode.empty_dir);
	assert(emptiedPlan.symlinks == [hopSymlink, tasksSymlink]);

	// Built-in symlinks merge with traversed ones and must agree on targets.
	auto builtinSymlinkPlan = planMounts(uncoveredPaths, null, [hopSymlink]);
	assert(builtinSymlinkPlan.symlinks == [hopSymlink, tasksSymlink]);
	assertThrown(planMounts(uncoveredPaths, null,
		[PlannedSandboxSymlink(hop, "elsewhere")]));

	// Two spellings resolving to the same path with conflicting modes fail at
	// the pure planning boundary without changing their logical registrations.
	auto tasksLink2 = buildPath(wsRoot, ".cydo", "tasks2"); // → hop/tasks too
	symlink(buildPath(hop, "tasks"), tasksLink2);
	SandboxPaths conflicting;
	conflicting.set(wsRoot, PathMode.ro, providerOrigin);
	conflicting.set(logicalTaskDir, PathMode.rw, taskOrigin);
	conflicting.set(buildPath(tasksLink2, "1"), PathMode.ro,
		planTestOrigin(SandboxPathOriginKind.launchRequirement, "symlink-conflict",
			buildPath(tasksLink2, "1")));
	assertThrown(planMounts(conflicting, null, null));
}

unittest
{
	import std.process : environment;

	auto hadHome = "HOME" in environment;

	auto env = ScopedEnv(["HOME": "/tmp/cydo-sandbox-home"]);

	SandboxConfig workspace;
	workspace.env["CYDO_TEMPLATE"] = "{{ env.HOME }}/cfg:~/bin";
	workspace.env["CYDO_LITERAL_VALUE"] = `{{ "~/from-expression" }}`;

	AgentSandboxConfig agent;
	agent.configureSandbox = (ref SandboxPaths paths, ref string[string] env, ref EnvironmentEntry[] driverEnv) {};

	auto resolved = resolveSandbox(SandboxConfig.init, SandboxConfig.init,
		workspace, agent, "", "");
	assert(resolved.env["CYDO_TEMPLATE"] == "/tmp/cydo-sandbox-home/cfg:/tmp/cydo-sandbox-home/bin");
	assert(resolved.env["CYDO_LITERAL_VALUE"] == "~/from-expression");
}

version (linux):

version (unittest)
{
	import cydo.runtime.launch.sandbox_paths : SandboxPathOriginKind;
	import std.logger.core : Logger, LogLevel, stdThreadLocalLog;

	private final class PlanWarningLogger : Logger
	{
		string[] messages;

		this()
		{
			super(LogLevel.all);
		}

		override protected void writeLogMsg(ref LogEntry payload) @safe
		{
			messages ~= payload.msg;
		}
	}

	private SandboxPathOrigin planTestOrigin(SandboxPathOriginKind kind,
		string scope_, string detail)
	{
		return SandboxPathOrigin(kind, scope_, detail);
	}

	private void assertPlanOriginEqual(SandboxPathOrigin left,
		SandboxPathOrigin right)
	{
		assert(left.kind == right.kind);
		assert(left.scope_ == right.scope_);
		assert(left.detail == right.detail);
	}

	private void assertPlanOriginsEqual(SandboxPathOrigin[] left,
		SandboxPathOrigin[] right)
	{
		assert(left.length == right.length);
		foreach (i, leftOrigin; left)
			assertPlanOriginEqual(leftOrigin, right[i]);
	}

	private void assertPlannedMountsEqual(PlannedSandboxMount[] left,
		PlannedSandboxMount[] right)
	{
		assert(left.length == right.length);
		foreach (i, leftMount; left)
		{
			auto rightMount = right[i];
			assert(leftMount.source == rightMount.source);
			assert(leftMount.destination == rightMount.destination);
			assert(leftMount.mode == rightMount.mode);
			assertPlanOriginsEqual(leftMount.origins, rightMount.origins);
		}
	}

	private void assertPlanViewsEqual(SandboxPathView[] left,
		SandboxPathView[] right)
	{
		assert(left.length == right.length);
		foreach (i, leftView; left)
		{
			auto rightView = right[i];
			assert(leftView.path == rightView.path);
			assert(leftView.effectiveMode == rightView.effectiveMode);
			assert(leftView.declaration.isNull == rightView.declaration.isNull);
			assert(leftView.requirement.isNull == rightView.requirement.isNull);
			assert(leftView.taskReadOnlyBy.isNull == rightView.taskReadOnlyBy.isNull);
			assert(leftView.finalReadOnlyBy.isNull == rightView.finalReadOnlyBy.isNull);
			if (!leftView.declaration.isNull)
			{
				assert(leftView.declaration.get.mode == rightView.declaration.get.mode);
				assertPlanOriginEqual(leftView.declaration.get.origin,
					rightView.declaration.get.origin);
			}
			if (!leftView.requirement.isNull)
			{
				assert(leftView.requirement.get.access == rightView.requirement.get.access);
				assertPlanOriginEqual(leftView.requirement.get.origin,
					rightView.requirement.get.origin);
			}
			if (!leftView.taskReadOnlyBy.isNull)
				assertPlanOriginEqual(leftView.taskReadOnlyBy.get,
					rightView.taskReadOnlyBy.get);
			if (!leftView.finalReadOnlyBy.isNull)
				assertPlanOriginEqual(leftView.finalReadOnlyBy.get,
					rightView.finalReadOnlyBy.get);
		}
	}

	private size_t planMountIndex(PlannedSandboxMount[] plan,
		string destination)
	{
		foreach (i, mount; plan)
			if (mount.destination == destination)
				return i;
		assert(false, "planned mount is missing destination " ~ destination);
		return 0;
	}
}

unittest
{
	import std.file : exists, mkdirRecurse, rmdirRecurse;
	import std.path : buildPath;
	import cydo.runtime.launch.sandbox_paths : SandboxPathOriginKind;

	auto scratch = TestDir("sv");
	auto root = realPath(scratch.path);

	auto parent = buildPath(root, "tree");
	auto alpha = buildPath(parent, "alpha");
	auto bravo = buildPath(parent, "bravo");
	auto child = buildPath(parent, "child");
	foreach (path; [alpha, bravo, child])
		mkdirRecurse(path);

	auto origin = planTestOrigin(SandboxPathOriginKind.builtinDefault,
		"ordering", "declared ordering");
	SandboxPaths forward;
	forward.set("/", PathMode.tmpfs, origin);
	forward.set(parent, PathMode.ro, origin);
	forward.set(alpha, PathMode.ro, origin);
	forward.set(bravo, PathMode.ro, origin);
	forward.set(child, PathMode.ro, origin);
	SandboxPaths reverse;
	reverse.set(child, PathMode.ro, origin);
	reverse.set(bravo, PathMode.ro, origin);
	reverse.set(alpha, PathMode.ro, origin);
	reverse.set(parent, PathMode.ro, origin);
	reverse.set("/", PathMode.tmpfs, origin);

	auto forwardPlan = planMounts(forward, null, null).mounts;
	auto reversePlan = planMounts(reverse, null, null).mounts;
	assertPlannedMountsEqual(forwardPlan, reversePlan);
	assert(forwardPlan.length == 5);
	assert(forwardPlan[0].destination == "/");
	assert(forwardPlan[0].source == "");
	assert(forwardPlan[0].mode == PathMode.tmpfs);
	assert(forwardPlan[1].destination == parent);
	assert(forwardPlan[2].destination == alpha);
	assert(forwardPlan[3].destination == bravo);
	assert(forwardPlan[4].destination == child);
}

unittest
{
	import std.file : exists, mkdirRecurse, rmdirRecurse, symlink;
	import std.path : buildPath;
	import cydo.runtime.launch.sandbox_paths : PathAccess, SandboxPathOriginKind;

	auto scratch = TestDir("sv");
	auto root = realPath(scratch.path);

	auto target = buildPath(root, "target");
	auto aliasA = buildPath(root, "alias-a");
	auto aliasB = buildPath(root, "alias-b");
	mkdirRecurse(target);
	symlink(target, aliasA);
	symlink(target, aliasB);

	auto provider = planTestOrigin(SandboxPathOriginKind.builtinDefault,
		"provider", root);
	auto declarationA = planTestOrigin(SandboxPathOriginKind.workspaceConfig,
		"z-scope", "declaration-a");
	auto requirementA = planTestOrigin(SandboxPathOriginKind.launchRequirement,
		"b-scope", "requirement-a");
	auto declarationB = planTestOrigin(SandboxPathOriginKind.globalConfig,
		"same-scope", "declaration-b");
	auto requirementB = planTestOrigin(SandboxPathOriginKind.agentRequirement,
		"a-scope", "requirement-b");
	auto taskReadOnly = planTestOrigin(SandboxPathOriginKind.taskReadOnly,
		"task", "task read-only");
	auto discoveryReadOnly = planTestOrigin(SandboxPathOriginKind.discoveryReadOnly,
		"discovery", "discovery read-only");

	SandboxPaths paths;
	paths.set(root, PathMode.ro, provider);
	paths.set(aliasA, PathMode.rw, declarationA);
	paths.require(aliasA, PathAccess.rw, requirementA);
	paths.set(aliasB, PathMode.rw, declarationB);
	paths.require(aliasB, PathAccess.rw, requirementB);
	paths.applyDiscoveryReadOnly(discoveryReadOnly);
	paths.applyTaskReadOnly(taskReadOnly);
	foreach (logicalAlias; [aliasA, aliasB])
	{
		auto view = paths.exact(logicalAlias).get;
		assert(!view.declaration.isNull);
		assert(!view.requirement.isNull);
		assert(!view.taskReadOnlyBy.isNull);
		assert(!view.finalReadOnlyBy.isNull);
	}

	auto plan = planMounts(paths, null, null).mounts;
	assert(plan.length == 2);
	auto targetMount = plan[planMountIndex(plan, target)];
	assert(targetMount.source == target);
	assert(targetMount.destination == target);
	assert(targetMount.mode == PathMode.ro);
	assertPlanOriginsEqual(targetMount.origins, [
		declarationB,
		declarationA,
		requirementB,
		requirementA,
		taskReadOnly,
		discoveryReadOnly,
	]);
}

unittest
{
	import std.file : exists, mkdirRecurse, rmdirRecurse, symlink;
	import std.path : buildPath;
	import cydo.runtime.launch.sandbox_paths : SandboxPathOriginKind;

	auto scratch = TestDir("sv");
	auto root = realPath(scratch.path);

	auto target = buildPath(root, "target");
	auto logicalRw = buildPath(root, "logical-rw");
	auto logicalTmpfs = buildPath(root, "logical-tmpfs");
	mkdirRecurse(target);
	symlink(target, logicalRw);
	symlink(target, logicalTmpfs);

	auto provider = planTestOrigin(SandboxPathOriginKind.builtinDefault,
		"provider-scope", root);
	auto rwOrigin = planTestOrigin(SandboxPathOriginKind.launchRequirement,
		"rw-scope", "rw-detail");
	auto tmpfsOrigin = planTestOrigin(SandboxPathOriginKind.workspaceConfig,
		"tmpfs-scope", "tmpfs-detail");
	SandboxPaths paths;
	paths.set(root, PathMode.ro, provider);
	paths.set(logicalRw, PathMode.rw, rwOrigin);
	paths.set(logicalTmpfs, PathMode.tmpfs, tmpfsOrigin);

	bool thrown;
	try
		planMounts(paths, null, null);
	catch (Exception e)
	{
		thrown = true;
		foreach (fragment; [target, logicalRw, logicalTmpfs, "rw", "tmpfs",
			rwOrigin.scope_, rwOrigin.detail, tmpfsOrigin.scope_, tmpfsOrigin.detail])
			assert(e.msg.canFind(fragment), e.msg);
	}
	assert(thrown);
}

unittest
{
	import std.file : exists, mkdirRecurse, rmdirRecurse;
	import std.path : buildPath;
	import cydo.runtime.launch.sandbox_paths : SandboxPathOriginKind;

	auto scratch = TestDir("sv");
	auto root = realPath(scratch.path);

	auto present = buildPath(root, "present");
	auto missing = buildPath(root, "missing");
	mkdirRecurse(present);
	auto origin = planTestOrigin(SandboxPathOriginKind.builtinDefault,
		"missing", "missing logical path");
	SandboxPaths paths;
	paths.set(present, PathMode.ro, origin);
	paths.set(missing, PathMode.rw, origin);
	auto snapshotBeforePlanning = paths.snapshot;

	auto previousLogger = stdThreadLocalLog;
	scope(exit) stdThreadLocalLog = previousLogger;
	auto warningLogger = new PlanWarningLogger;
	stdThreadLocalLog = warningLogger;

	// A missing logical entry is warned about and skipped, but remains in the
	// registry's detached logical snapshot.
	auto plan = planMounts(paths, null, null).mounts;
	assert(plan.length == 1);
	assert(plan[0].destination == present);
	assert(warningLogger.messages.length == 1);
	assert(warningLogger.messages[0].canFind("sandbox: skipping non-existent path"));
	assert(warningLogger.messages[0].canFind(missing));
	assertPlanViewsEqual(snapshotBeforePlanning, paths.snapshot);
}

unittest // Dangling configured aliases are skipped for both host bind modes.
{
	import std.file : symlink;
	import std.path : buildPath;

	auto scratch = TestDir("sv");
	auto root = realPath(scratch.path);
	auto missing = buildPath(root, "missing");
	auto oneHop = buildPath(root, "one-hop");
	auto twoHops = buildPath(root, "two-hops");
	symlink(missing, oneHop);
	symlink(oneHop, twoHops);

	auto previousLogger = stdThreadLocalLog;
	scope(exit) stdThreadLocalLog = previousLogger;
	auto warningLogger = new PlanWarningLogger;
	stdThreadLocalLog = warningLogger;

	foreach (mode; [PathMode.ro, PathMode.rw])
		foreach (aliasPath; [oneHop, twoHops])
		{
			auto context = format("%s alias %s", mode, aliasPath);
			SandboxPaths paths;
			paths.set(aliasPath, mode, planTestOrigin(
				SandboxPathOriginKind.workspaceConfig, "workspace", aliasPath));
			warningLogger.messages = null;

			auto plan = planMounts(paths, null, null);
			assert(plan.mounts.length == 0, context);
			assert(plan.symlinks.length == 0, context);
			assert(warningLogger.messages.length == 1, context);
			assert(warningLogger.messages[0].canFind("sandbox: skipping non-existent path"),
				context);
			assert(warningLogger.messages[0].canFind(aliasPath), context);
		}
}

unittest
{
	import std.file : exists, mkdirRecurse, rmdirRecurse;
	import std.path : buildPath;
	import cydo.runtime.launch.sandbox_paths : SandboxPathOriginKind;

	auto scratch = TestDir("sv");
	auto root = realPath(scratch.path);

	auto mounted = buildPath(root, "mounted");
	mkdirRecurse(mounted);
	auto origin = planTestOrigin(SandboxPathOriginKind.builtinDefault,
		"detached", "original origin");
	SandboxPaths paths;
	paths.set(mounted, PathMode.ro, origin);
	auto snapshotBeforePlanning = paths.snapshot;
	auto firstPlan = planMounts(paths, null, null).mounts;
	auto separatelyReturnedPlan = planMounts(paths, null, null).mounts;
	assertPlannedMountsEqual(firstPlan, separatelyReturnedPlan);
	assertPlanViewsEqual(snapshotBeforePlanning, paths.snapshot);

	firstPlan[0].source = "changed-source";
	firstPlan[0].destination = "changed-destination";
	firstPlan[0].mode = PathMode.tmpfs;
	firstPlan[0].origins[0].detail = "changed-origin";
	assertPlanViewsEqual(snapshotBeforePlanning, paths.snapshot);
	assert(separatelyReturnedPlan[0].source == mounted);
	assert(separatelyReturnedPlan[0].destination == mounted);
	assert(separatelyReturnedPlan[0].mode == PathMode.ro);
	assertPlanOriginEqual(separatelyReturnedPlan[0].origins[0], origin);

	auto repeatedPlan = planMounts(paths, null, null).mounts;
	assertPlannedMountsEqual(separatelyReturnedPlan, repeatedPlan);
	assertPlanViewsEqual(snapshotBeforePlanning, paths.snapshot);
}

unittest
{
	import std.file : exists, mkdirRecurse, rmdirRecurse;
	import std.path : buildPath;
	import cydo.runtime.launch.sandbox_paths : SandboxPathOriginKind;

	auto scratch = TestDir("sv");
	auto root = realPath(scratch.path);

	auto parent = buildPath(root, "masked");
	auto alpha = buildPath(parent, "alpha");
	auto bravo = buildPath(parent, "bravo");
	auto cider = buildPath(parent, "cider");
	foreach (path; [alpha, bravo, cider])
		mkdirRecurse(path);

	auto origin = planTestOrigin(SandboxPathOriginKind.builtinDefault,
		"masked-children", "declared mount");
	SandboxPaths parentFirst;
	parentFirst.set(parent, PathMode.tmpfs, origin);
	parentFirst.set(alpha, PathMode.ro, origin);
	parentFirst.set(bravo, PathMode.rw, origin);
	parentFirst.set(cider, PathMode.always_rw, origin);
	SandboxPaths childrenFirst;
	childrenFirst.set(cider, PathMode.always_rw, origin);
	childrenFirst.set(bravo, PathMode.rw, origin);
	childrenFirst.set(alpha, PathMode.ro, origin);
	childrenFirst.set(parent, PathMode.tmpfs, origin);

	auto parentFirstPlan = planMounts(parentFirst, null, null).mounts;
	auto childrenFirstPlan = planMounts(childrenFirst, null, null).mounts;
	assertPlannedMountsEqual(parentFirstPlan, childrenFirstPlan);
	assert(parentFirstPlan.length == 4);
	assert(parentFirstPlan[0].destination == parent);
	assert(parentFirstPlan[0].source == "");
	assert(parentFirstPlan[0].mode == PathMode.tmpfs);
	assert(parentFirstPlan[1].destination == alpha);
	assert(parentFirstPlan[1].source == alpha);
	assert(parentFirstPlan[1].mode == PathMode.ro);
	assert(parentFirstPlan[2].destination == bravo);
	assert(parentFirstPlan[2].source == bravo);
	assert(parentFirstPlan[2].mode == PathMode.rw);
	assert(parentFirstPlan[3].destination == cider);
	assert(parentFirstPlan[3].source == cider);
	assert(parentFirstPlan[3].mode == PathMode.always_rw);
}

unittest // Optional Git binds preserve physical host mounts and masks.
{
	import std.file : symlink, write;
	import std.path : buildPath;

	auto scratch = TestDir("optional-read");
	auto logicalParent = realPath(scratch.sub("home"));
	auto physicalParent = realPath(scratch.sub("dotfiles"));
	auto logical = buildPath(logicalParent, ".gitconfig");
	auto aliasPath = buildPath(logicalParent, "alias");
	auto physical = buildPath(physicalParent, "config");
	write(physical, "");
	symlink(physical, logical);
	symlink(physical, aliasPath);
	auto link = PlannedSandboxSymlink(logical, physical);
	auto origin = planTestOrigin(SandboxPathOriginKind.globalConfig, "test", physical);
	SandboxPaths paths;
	auto plan = (string[] defaults) => planMounts(paths, null, null, null,
		PlannedSandboxMount.init, null, defaults);

	foreach (mode; [PathMode.rw, PathMode.ro, PathMode.always_rw])
	{
		paths = SandboxPaths.init;
		paths.set(physical, mode, origin);
		auto before = paths.snapshot;
		auto result = plan([logical]);
		assertPlannedMountsEqual(result.mounts, plan(null).mounts);
		assert(result.mounts.length == 1 && result.mounts[0].mode == mode);
		assert(result.symlinks == [link]);
		assert(result.visibleDefaultReadPaths == [logical]);
		assertPlanViewsEqual(before, paths.snapshot);
	}

	paths = SandboxPaths.init;
	paths.set(physicalParent, PathMode.rw, origin);
	auto result = plan([logical]);
	assertPlannedMountsEqual(result.mounts, plan(null).mounts);
	assert(result.mounts.length == 1 && result.mounts[0].destination == physicalParent);
	assert(result.symlinks == [link]);
	assert(result.visibleDefaultReadPaths == [logical]);

	paths = SandboxPaths.init;
	paths.set(logicalParent, PathMode.rw, origin);
	result = plan([logical]);
	assert(result.mounts.length == 2);
	assert(result.mounts[planMountIndex(result.mounts, physical)].mode == PathMode.ro);
	assert(result.symlinks.length == 0);
	assert(result.visibleDefaultReadPaths == [logical]);

	foreach (mask; [
		PlannedSandboxMount("", physical, PathMode.empty_file),
		PlannedSandboxMount("", logical, PathMode.empty_file),
		PlannedSandboxMount("", physicalParent, PathMode.tmpfs),
		PlannedSandboxMount("", physicalParent, PathMode.empty_dir),
		PlannedSandboxMount("", logicalParent, PathMode.tmpfs),
	])
	{
		paths = SandboxPaths.init;
		paths.set(mask.destination, mask.mode, origin);
		result = plan([logical]);
		auto withoutDefaults = plan(null);
		assertPlannedMountsEqual(result.mounts, withoutDefaults.mounts);
		assert(result.symlinks == withoutDefaults.symlinks);
		assert(result.visibleDefaultReadPaths.length == 0);
	}

	paths = SandboxPaths.init;
	result = plan([aliasPath, buildPath(logicalParent, "missing"), logical]);
	assert(result.mounts.length == 1);
	auto mount = result.mounts[0];
	assert(mount.source == physical && mount.destination == physical && mount.mode == PathMode.ro);
	assert(mount.origins == [planTestOrigin(SandboxPathOriginKind.builtinDefault, "renderer", aliasPath)]);
	assert(result.symlinks == [link, PlannedSandboxSymlink(aliasPath, physical)]);
	assert(result.visibleDefaultReadPaths == [aliasPath, logical]);
}

unittest // Optional reads require readable regular files and propagate symlink loops.
{
	import core.stdc.errno : ELOOP;
	import core.sys.posix.unistd : getuid;
	import std.exception : collectException, ErrnoException;
	import std.file : setAttributes, symlink, write;
	import std.path : buildPath;

	auto scratch = TestDir("optional-read-access");
	auto root = realPath(scratch.path);
	auto file = buildPath(root, "file");
	auto directory = realPath(scratch.sub("directory"));
	auto directoryLink = buildPath(root, "directory-link");
	auto unreadable = buildPath(root, "unreadable");
	auto loop = buildPath(root, "loop");
	write(file, "");
	write(unreadable, "");
	symlink(directory, directoryLink);
	symlink("loop", loop);
	assert(getuid() != 0, "Unreadable default read fixture requires a non-root test runner");
	setAttributes(unreadable, 0);

	SandboxPaths paths;
	auto plan = (string[] defaults) => planMounts(paths, null, null, null,
		PlannedSandboxMount.init, null, defaults);
	auto result = plan([directory, directoryLink, buildPath(root, "missing"),
		buildPath(file, "child"), unreadable, file]);
	assert(result.visibleDefaultReadPaths == [file]);
	assert(result.mounts.length == 1);
	assert(result.mounts[0].source == file && result.mounts[0].destination == file
		&& result.mounts[0].mode == PathMode.ro);
	assert(result.symlinks.length == 0);

	auto error = collectException!ErrnoException(plan([loop]));
	assert(error !is null && error.errno == ELOOP, loop);
}

unittest // Optional reads cannot expose the control directory through a file or symlink.
{
	import std.exception : collectException;
	import std.file : symlink, write;
	import std.path : buildPath;

	auto scratch = TestDir("optional-read-control");
	auto root = realPath(scratch.path);
	auto control = realPath(scratch.sub("control"));
	auto privateFile = buildPath(control, "private");
	auto insideLink = buildPath(control, "link");
	auto publicFile = buildPath(root, "public");
	write(privateFile, "");
	write(publicFile, "");
	symlink(publicFile, insideLink);

	SandboxPaths paths;
	auto defaults = [privateFile, insideLink];
	auto unmounted = planMounts(paths, null, null, control, PlannedSandboxMount.init,
		null, defaults);
	assert(unmounted.visibleDefaultReadPaths.length == 0);
	assert(unmounted.mounts.length == 0);
	assert(unmounted.symlinks.length == 0);

	auto origin = planTestOrigin(SandboxPathOriginKind.globalConfig, "test", root);
	paths.set(root, PathMode.ro, origin);
	auto result = planMounts(paths, null, null, control, PlannedSandboxMount.init,
		null, defaults);
	assert(result.visibleDefaultReadPaths.length == 0);
	assert(result.symlinks.length == 0);
	assert(result.mounts.length == 2);
	auto mask = result.mounts[planMountIndex(result.mounts, control)];
	assert(mask.source == "" && mask.mode == PathMode.empty_dir);

	foreach (required; [false, true])
	{
		SandboxPaths invalid;
		if (required)
			invalid.require(privateFile, PathAccess.ro,
				planTestOrigin(SandboxPathOriginKind.launchRequirement, "test", privateFile));
		else
			invalid.set(privateFile, PathMode.ro, origin);
		auto error = collectException(planMounts(invalid, null, null, control));
		assert(error !is null
			&& error.msg == "Cannot bind a path inside the CyDo control directory: " ~ privateFile);
	}
}

unittest // A shared temporary directory's projected control mask also blocks optional reads.
{
	import std.file : write;
	import std.path : buildPath;

	auto scratch = TestDir("optional-read-shared-tmp");
	auto sharedTmp = realPath(scratch.sub("shared"));
	auto control = realPath(scratch.sub("shared/control"));
	// Use a private destination to model the renderer's prior bind on /tmp.
	auto sandboxTmp = realPath(scratch.sub("tmp"));
	auto projectedControl = realPath(scratch.sub("tmp/control"));
	auto projectedConfig = buildPath(projectedControl, "config");
	write(projectedConfig, "");

	SandboxPaths paths;
	auto priorBind = PlannedSandboxMount(sharedTmp, sandboxTmp, PathMode.rw);
	auto result = planMounts(paths, null, null, control, priorBind, null, [projectedConfig]);
	assert(result.visibleDefaultReadPaths.length == 0);
	assert(result.mounts.length == 1);
	auto mask = result.mounts[0];
	assert(mask.destination == projectedControl && mask.source == "" && mask.mode == PathMode.empty_dir);
}

unittest // Device mounts use physical paths and preserve the configured alias.
{
	import std.file : symlink;
	import std.path : buildPath;

	auto scratch = TestDir("sv");
	auto directory = realPath(scratch.sub("devices"));
	auto aliasPath = buildPath(realPath(scratch.sub("by-path")), "test-device");
	enum node = "/dev/null";
	auto origin = planTestOrigin(SandboxPathOriginKind.workspaceConfig,
		"device workspace", aliasPath);
	symlink(node, aliasPath);

	foreach (devicePath; [node, aliasPath])
	{
		SandboxPaths paths;
		paths.set(devicePath, PathMode.dev, origin);
		paths.set(directory, PathMode.dev, origin);
		auto plan = planMounts(paths, null, null);
		assert(plan.mounts.length == 2);
		foreach (destination; [node, directory])
		{
			auto mount = plan.mounts[planMountIndex(plan.mounts, destination)];
			assert(mount.source == destination);
			assert(mount.mode == PathMode.dev);
		}
		if (devicePath == aliasPath)
			assert(plan.symlinks == [PlannedSandboxSymlink(aliasPath, node)]);
		else
			assert(plan.symlinks.length == 0);
	}
}

unittest // A dangling device alias is warned about and skipped with or without a read-only cap.
{
	import std.file : symlink;
	import std.path : buildPath;

	auto scratch = TestDir("sv");
	auto root = realPath(scratch.path);
	auto aliasPath = buildPath(root, "device-alias");
	auto intermediate = buildPath(root, "intermediate");
	symlink(buildPath(root, "missing-device"), intermediate);
	symlink(intermediate, aliasPath);

	auto origin = planTestOrigin(SandboxPathOriginKind.workspaceConfig,
		"device workspace", aliasPath);

	auto previousLogger = stdThreadLocalLog;
	scope(exit) stdThreadLocalLog = previousLogger;
	auto warningLogger = new PlanWarningLogger;
	stdThreadLocalLog = warningLogger;

	void assertSkipped(ref SandboxPaths paths, PathMode expectedMode, string context)
	{
		assert(paths.exact(aliasPath).get.effectiveMode == expectedMode, context);
		warningLogger.messages = null;

		auto plan = planMounts(paths, null, null);
		assert(plan.mounts.length == 0, context);
		assert(plan.symlinks.length == 0, context);
		assert(warningLogger.messages.length == 1, context);
		assert(warningLogger.messages[0].canFind("sandbox: skipping non-existent path"),
			context);
		assert(warningLogger.messages[0].canFind(aliasPath), context);
	}

	SandboxPaths uncapped;
	uncapped.set(aliasPath, PathMode.dev, origin);
	assertSkipped(uncapped, PathMode.dev, "uncapped");

	SandboxPaths discoveryCapped;
	discoveryCapped.set(aliasPath, PathMode.dev, origin);
	discoveryCapped.applyDiscoveryReadOnly(planTestOrigin(
		SandboxPathOriginKind.discoveryReadOnly, "discovery", "discovery read-only"));
	assertSkipped(discoveryCapped, PathMode.ro, "discovery-capped");

	SandboxPaths exactCapped;
	exactCapped.set(aliasPath, PathMode.dev, origin);
	exactCapped.restrictExactToReadOnly(aliasPath, planTestOrigin(
		SandboxPathOriginKind.exactReadOnly, "exact", "exact read-only"));
	assertSkipped(exactCapped, PathMode.ro, "exact-capped");
}

unittest // An invalid device declaration identifies the config that supplied it.
{
	import std.exception : collectException;
	import std.file : write;
	import std.path : buildPath;

	auto scratch = TestDir("sv");
	auto file = buildPath(realPath(scratch.path), "regular-file");
	write(file, "");
	auto origin = planTestOrigin(SandboxPathOriginKind.workspaceConfig,
		"device workspace", "configured device entry");
	SandboxPaths paths;
	paths.set(file, PathMode.dev, origin);

	auto error = collectException(planMounts(paths, null, null));
	assert(error !is null);
	foreach (fragment; [file, "dev", origin.scope_, origin.detail])
		assert(error.msg.canFind(fragment), error.msg);
}
