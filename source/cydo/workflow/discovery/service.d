module cydo.workflow.discovery.service;

version (unittest) import cydo.foundation.testing : TestDir;

version (unittest) import cydo.runtime.launch.types : testLaunchVariant;
import std.algorithm : any, filter, joiner, map;
import std.array : array;
import std.conv : to;
import std.exception : enforce;
import std.file : exists, isFile;
import std.format : format;
import std.json : parseJSON;
import std.logger : tracef, warningf;
import std.path : buildPath, isAbsolute;
import std.stdio : File;
import std.typecons : Nullable;

import ae.net.asockets : onNextTick, socketManager;
import ae.utils.promise : all, Promise, resolve;
import ae.utils.promise.await : async, await;
import ae.utils.promise.concurrency : threadAsync;

import cydo.agent.process : collectCommandOutput, SandboxedCommandResult;
import cydo.runtime.launch.invocation : SpawnInvocation, TaskSpawnOptions;
import cydo.agent.resolver : checkedAgentExecutable, isConfiguredAgentName, resolveConfiguredAgent;
import cydo.agent.contract : Agent, DiscoveredSession, NativeSessionMetadataAgent, SessionMeta;
import cydo.runtime.config : AgentConfig, AgentDriver, CydoConfig, WorkspaceConfig;
import cydo.domain.storage.persistence : Durability, Persistence;
import cydo.foundation.platform.path : bestEffortProjectPathIdentity, canonicalProjectPath;
import cydo.workflow.discovery.scanner : discoveryProjectName;
import cydo.workflow.history.native_history : ConfiguredNativeHistoryContext, ResolvedNativeHistoryContext;
import cydo.runtime.launch.types : LaunchLease, RuntimeDirBase, NativeHistoryProfile, ProcessLaunch, ResolvedSandbox;
import cydo.runtime.launch.sandbox : cydoBinaryPath, prepareCommandLaunch, prepareProcessLaunch,
	resolveSandboxForDiscovery;
import cydo.protocol : ProjectInfo, WorkspaceDiscoveryState, WorkspaceInfo;
import cydo.workflow.workspace.task_path_resolver : TaskPathResolver;

package(cydo):

struct DiscoveryTaskSnapshot
{
	int tid;
	int parentTid;
	string projectPath;
}

struct NativeSessionKey
{
	AgentDriver driver;
	string profileRoot;
	string sessionId;
}

alias NativeSessionOwners = int[NativeSessionKey];

struct NativeSessionCandidates
{
	bool[AgentDriver] drivers;
	bool[AgentDriver][string] sessions;
}

struct ImportableScanRecord
{
	NativeSessionKey key;
	DiscoveredSession discovered;
	string agentName;
	ConfiguredNativeHistoryContext[] producingContexts;
	ulong scanGeneration;
}

struct ImportableTaskSpec
{
	string projectPath;
	string agentName;
	string title;
	long lastActive;
	ImportableScanRecord scanRecord;
}

alias ImportableReconciliationCommit = void delegate();

struct ImportFailure
{
	AgentDriver driver;
	string profileRoot;
	string reason;
}

struct DiscoveryServiceHost
{
	Promise!void delegate(const(string)[] paths) admitProjects;
	RuntimeDirBase runtimeBase;
	DiscoveryTaskSnapshot[int] delegate() snapshotTasks;
	NativeSessionOwners delegate(const ref NativeSessionCandidates) snapshotNativeSessionOwners;
	ConfiguredNativeHistoryContext[] delegate() snapshotNativeHistoryContexts;
	Agent delegate(string agentName) tryConfiguredAgent;
	ResolvedNativeHistoryContext delegate(Agent agent,
		const ref ConfiguredNativeHistoryContext context)
		resolveCurrentNativeHistoryContext;
	Persistence.CacheRow[] delegate() loadSessionMetaCache;
	void delegate(scope void delegate() work) withMutationTransaction;
	ImportableReconciliationCommit delegate(ulong scanGeneration,
		ImportableTaskSpec[] desired)
		reconcileImportableTasks;
	void delegate() workspaceMembershipChanged;
	void delegate(WorkspaceInfo[] workspaces) broadcastWorkspaces;
	void delegate(bool active) broadcastScanStatus;
	void delegate() workspacesDiscovered;
	void delegate(string driverName, string profileRoot, string sessionId)
		deleteSessionMetaCacheEntry;
	void delegate(string driverName, string profileRoot) deleteSessionMetaCacheGroup;
	void delegate(string driverName, string profileRoot, string sessionId,
		long mtime, string projectPath, string title, bool hasMessages, string ownerSessionId)
		upsertSessionMetaCache;
	void delegate(string[string] errorsByWorkspace) reportDiscoveryFailures;
	void delegate(ImportFailure[] failures) reportImportFailures;
}

private struct DiscoveryCandidate
{
	ConfiguredNativeHistoryContext context;
	Agent agent;
	ResolvedNativeHistoryContext resolved;
}

private struct DiscoveryGroup
{
	Agent agent;
	NativeHistoryProfile profile;
	string importAgentName;
	ConfiguredNativeHistoryContext[] producingContexts;
}

struct DiscoveryScanInput
{
	DiscoveryGroup[] groups;
	bool[string] knownSessionKeys;
	Persistence.CacheRow[string] cacheMap;
	ulong scanGeneration;
}

struct ScannedSessionRecord
{
	ImportableScanRecord scanRecord;
	long mtime;
	string title;
	string projectPath;
	bool fromCache;
	bool hasMessages = true;
	bool metaReadFailed;
	string nativeTitle;
	string ownerSessionId;
}

struct DiscoveryScanOutput
{
	ScannedSessionRecord[] records;
	string[string] failedGroups;
}

struct WorkspaceDiscoveryJob
{
	string workspace;
	ProcessLaunch launch;
	string[] argv;
}

struct WorkspaceDiscoveryOutcome
{
	string workspace;
	bool ok;
	string error;
	ProjectInfo[] projects;
}

class DiscoveryService
{
	private DiscoveryServiceHost host_;
	private WorkspaceInfo[] workspacesInfo_;
	private const(WorkspaceConfig)[] discoveryWorkspaces_;
	private bool scanInProgress_;
	private ulong scanGeneration_;
	private ulong discoveryGeneration_;
	private bool discoveryInFlight_;
	private bool sessionEnumerationRequested_;
	private bool enumerationInFlight_;
	private bool closed_;
	private Promise!void[] workspacesSettledWaiters_;
	private Promise!DiscoveryScanOutput delegate(DiscoveryScanInput) runScan_;
	private Promise!(SessionMeta[string])[string] metadataListings_;
	private Promise!(WorkspaceDiscoveryOutcome[]) delegate(WorkspaceDiscoveryJob[]) runDiscovery_;

	this(DiscoveryServiceHost host,
		Promise!DiscoveryScanOutput delegate(DiscoveryScanInput) runScan = null,
		Promise!(WorkspaceDiscoveryOutcome[]) delegate(WorkspaceDiscoveryJob[]) runDiscovery = null)
	{
		host_ = host;
		runScan_ = runScan !is null ? runScan : (DiscoveryScanInput input) => runScanAsync(input);
		runDiscovery_ = runDiscovery !is null ? runDiscovery
			: (WorkspaceDiscoveryJob[] jobs) => runDiscoveryAsync(jobs);
	}

	@property ref WorkspaceInfo[] workspacesInfo()
	{
		return workspacesInfo_;
	}

	@property bool scanInProgress() const
	{
		return scanInProgress_;
	}

	void refresh(const ref CydoConfig config)
	{
		assert(!closed_);
		sessionEnumerationRequested_ = true;
		discoverWorkspaces(config);
	}

	void discoverWorkspaces(const ref CydoConfig config)
	{
		assert(!closed_);
		auto generation = ++discoveryGeneration_;
		discoveryInFlight_ = true;

		string[string] previousRoots;
		foreach (ref ws; discoveryWorkspaces_)
			previousRoots[ws.name] = ws.root;
		WorkspaceInfo[string] previousInfo;
		foreach (ref wi; workspacesInfo_)
			if (wi.discovery != WorkspaceDiscoveryState.pending)
				previousInfo[wi.name] = wi;

		const(WorkspaceConfig)[] workspaces = config.workspaces;
		discoveryWorkspaces_ = workspaces;
		workspacesInfo_ = null;
		foreach (ref ws; workspaces)
		{
			auto wi = WorkspaceInfo(ws.name, null, ws.default_agent, ws.default_task_type);
			if (auto previous = ws.name in previousInfo)
				if (previousRoots[ws.name] == ws.root)
				{
					wi.projects = previous.projects;
					wi.discovery = previous.discovery;
				}
			workspacesInfo_ ~= wi;
		}
		refreshVirtualProjects();
		updateScanStatus();

		WorkspaceDiscoveryJob[] jobs;
		LaunchLease[] leases;
		WorkspaceDiscoveryOutcome[] prepFailures;
		foreach (ref ws; workspaces)
		{
			try
			{
				auto sandbox = resolveSandboxForDiscovery(
					config.sandbox, ws.sandbox, ws.root, ws.name);
				sandbox.runtimeBase = host_.runtimeBase;
				auto lease = prepareCommandLaunch(sandbox, "/");
				scope (failure) lease.release();
				auto argv = [cydoBinaryPath]
					~ ["discover", ws.root, ws.name, ws.project_discovery.is_project,
						ws.project_discovery.recurse_when]
					~ ws.exclude;
				jobs ~= WorkspaceDiscoveryJob(ws.name, lease.launch, argv);
				leases ~= lease;
			}
			catch (Exception e)
				prepFailures ~= WorkspaceDiscoveryOutcome(ws.name, false, e.msg);
		}

		runDiscovery_(jobs).then((WorkspaceDiscoveryOutcome[] outcomes) {
			auto paths = outcomes.map!(outcome => outcome.projects).joiner.map!(project => project.path).array;
			return host_.admitProjects(paths).then(() => outcomes);
		}).then((WorkspaceDiscoveryOutcome[] outcomes) {
			foreach (lease; leases)
				lease.release();
			if (generation != discoveryGeneration_)
				return;

			WorkspaceDiscoveryOutcome[string] byWorkspace;
			foreach (ref outcome; outcomes)
				byWorkspace[outcome.workspace] = outcome;
			foreach (ref outcome; prepFailures)
				byWorkspace[outcome.workspace] = outcome;

			WorkspaceInfo*[string] infoByWorkspace;
			foreach (ref wi; workspacesInfo_)
				infoByWorkspace[wi.name] = &wi;

			string[string] errorsByWorkspace;
			foreach (ref ws; workspaces)
			{
				auto outcome = byWorkspace[ws.name];
				if (!outcome.ok)
					errorsByWorkspace[ws.name] = outcome.error;

				auto current = ws.name in infoByWorkspace;
				if (current is null)
					continue;
				auto wi = *current;
				wi.projects = outcome.ok ? outcome.projects : null;
				wi.discovery = outcome.ok ? WorkspaceDiscoveryState.ready : WorkspaceDiscoveryState.failed;

				tracef("Workspace '%s' (%s): %d project(s)", ws.name, ws.root, wi.projects.length);
				foreach (ref p; wi.projects)
					tracef("  - %s (%s)", p.name, p.path);
			}

			refreshVirtualProjects();
			host_.reportDiscoveryFailures(errorsByWorkspace);
			host_.broadcastWorkspaces(workspacesInfo_);
			host_.workspacesDiscovered();

			auto settled = workspacesSettledWaiters_;
			workspacesSettledWaiters_ = null;
			foreach (waiter; settled)
				waiter.fulfill();

			discoveryInFlight_ = false;
			if (sessionEnumerationRequested_)
			{
				sessionEnumerationRequested_ = false;
				enumerateSessions();
			}
			updateScanStatus();
		}, (Exception e) {
			foreach (lease; leases)
				lease.release();
			if (generation == discoveryGeneration_)
				throw e;
		}).except(&failFast).ignoreResult();
	}

	Promise!T afterWorkspacesSettled(T)(Promise!T delegate() lookup)
	{
		return workspacesSettled().then(() {
			// A reload can add a pending workspace before this continuation runs.
			if (hasPendingWorkspaces())
				return afterWorkspacesSettled(lookup);
			return lookup();
		});
	}

	bool workspaceHasProject(string workspace, string projectPath) const
	{
		if (workspace.length == 0 || projectPath.length == 0)
			return false;
		foreach (ref wi; workspacesInfo_)
		{
			if (wi.name != workspace)
				continue;
			foreach (ref project; wi.projects)
				if (project.path == projectPath)
					return true;
			break;
		}
		return false;
	}

	private void collectWorkspacesWithProject(string projectPath, ref bool[string] names) const
	{
		if (projectPath.length == 0)
			return;
		foreach (ref wi; workspacesInfo_)
		{
			foreach (ref project; wi.projects)
			{
				if (project.path == projectPath)
				{
					names[wi.name] = true;
					break;
				}
			}
		}
	}

	string[] workspacesWithProject(string projectPath) const
	{
		import std.algorithm : sort;

		bool[string] names;
		collectWorkspacesWithProject(projectPath, names);
		return names.keys.sort.array;
	}

	bool placementsShareWorkspace(string aWorkspace, string aProjectPath, string bWorkspace, string bProjectPath) const
	{
		if (aWorkspace.length > 0 && bWorkspace.length > 0)
			return aWorkspace == bWorkspace;

		if (aWorkspace.length > 0 || bWorkspace.length > 0)
		{
			auto pinnedWorkspace = aWorkspace.length > 0 ? aWorkspace : bWorkspace;
			auto unpinnedProjectPath = aWorkspace.length == 0 ? aProjectPath : bProjectPath;
			return workspaceHasProject(pinnedWorkspace, unpinnedProjectPath);
		}

		bool[string] aWorkspaces;
		bool[string] bWorkspaces;
		collectWorkspacesWithProject(aProjectPath, aWorkspaces);
		collectWorkspacesWithProject(bProjectPath, bWorkspaces);
		foreach (wsName, _; aWorkspaces)
			if (wsName in bWorkspaces)
				return true;

		// Legacy fallback for tasks created before workspace pinning.
		return aProjectPath.length > 0 && aProjectPath == bProjectPath;
	}

	private bool hasPendingWorkspaces() const
	{
		return workspacesInfo_.any!(wi => wi.discovery == WorkspaceDiscoveryState.pending);
	}

	private Promise!void workspacesSettled()
	{
		if (!hasPendingWorkspaces())
			return resolve();

		auto waiter = new Promise!void;
		workspacesSettledWaiters_ ~= waiter;
		return waiter;
	}

	void close()
	{
		++discoveryGeneration_;
		++scanGeneration_;
		closed_ = true;
	}

	private static Promise!(WorkspaceDiscoveryOutcome[]) runDiscoveryAsync(WorkspaceDiscoveryJob[] jobs)
	{
		return all(jobs.map!(job => runDiscoveryJob(job)).array);
	}

	private static Promise!WorkspaceDiscoveryOutcome runDiscoveryJob(WorkspaceDiscoveryJob job)
	{
		auto invocation = SpawnInvocation.forTask(job.launch, job.argv,
			TaskSpawnOptions(mergeStderr: true));
		auto workspace = job.workspace;
		return collectCommandOutput(invocation).then((SandboxedCommandResult result) {
			auto output = cast(string) result.stdout;
			if (result.status != 0)
				return resolve(WorkspaceDiscoveryOutcome(workspace, false,
					format("exit %d: %s", result.status, output)));
			return threadAsync(() {
				ProjectInfo[] projects;
				auto json = parseJSON(output);
				foreach (entry; json.array)
					projects ~= ProjectInfo(entry["name"].str,
						canonicalProjectPath(entry["path"].str), false, true);
				return WorkspaceDiscoveryOutcome(workspace, true, "", projects);
			});
		}).then((WorkspaceDiscoveryOutcome outcome) => outcome,
			(Exception error) => WorkspaceDiscoveryOutcome(workspace, false, error.msg));
	}

	private void enumerateSessions()
	{
		++scanGeneration_;
		auto generation = scanGeneration_;
		enumerationInFlight_ = true;
		updateScanStatus();
		auto groups = buildDiscoveryGroups();
		NativeSessionCandidates candidates;
		foreach (ref group; groups)
			candidates.drivers[group.agent.driver] = true;
		auto knownSessionKeys = knownNativeSessionKeys(host_.snapshotNativeSessionOwners(candidates));

		Persistence.CacheRow[string] cacheMap;
		foreach (row; host_.loadSessionMetaCache())
			cacheMap[sessionKey(row.driverName, row.profileRoot, row.sessionId)] = row;

		bool[string] producedGroups;
		foreach (ref group; groups)
			producedGroups[groupKey(group.agent.driver, group.profile.root)] = true;

		auto scanInput = DiscoveryScanInput(
			groups,
			knownSessionKeys,
			cacheMap,
			generation,
		);

		runScan_(scanInput).then((DiscoveryScanOutput output) {
			return generation == scanGeneration_ ? enrichSessionMetadata(groups, output) : resolve(output);
		}).then((DiscoveryScanOutput output) {
			if (generation != scanGeneration_)
				return resolve(output);
			auto paths = output.records.map!(record => record.projectPath).filter!(path => path.length > 0).array;
			return host_.admitProjects(paths).then(() => output);
		}).then((DiscoveryScanOutput output) {
			if (generation != scanGeneration_)
				return;
			ScannedSessionRecord[] results;
			bool[string] currentByDiscoveredKey;
			foreach (ref result; output.records)
			{
				auto nativeKey = result.scanRecord.key;
				auto key = sessionKey(nativeKey);
				assert(key !in currentByDiscoveredKey,
					format("native session discovery returned duplicate session ID %s for %s/%s",
						nativeKey.sessionId, to!string(nativeKey.driver), nativeKey.profileRoot));
				auto current = scanRecordStillCurrent(result.scanRecord);
				currentByDiscoveredKey[key] = current;
				if (current)
					results ~= result;
			}

			ImportableReconciliationCommit commit;
			host_.withMutationTransaction({
				bool[string] deletedGroups;
				foreach (key, row; cacheMap)
				{
					auto cacheGroup = groupKey(row.driverName, row.profileRoot);
					if (cacheGroup !in producedGroups)
					{
						if (cacheGroup !in deletedGroups)
						{
							host_.deleteSessionMetaCacheGroup(row.driverName, row.profileRoot);
							deletedGroups[cacheGroup] = true;
						}
					}
					else if (cacheGroup !in output.failedGroups
						&& !currentByDiscoveredKey.get(key, false))
						host_.deleteSessionMetaCacheEntry(row.driverName, row.profileRoot,
							row.sessionId);
				}

				NativeSessionCandidates candidates;
				foreach (ref result; results)
				{
					auto key = result.scanRecord.key;
					candidates.sessions[key.sessionId][key.driver] = true;
				}
				auto currentKnownSessions = knownNativeSessionKeys(host_.snapshotNativeSessionOwners(candidates));
				ImportableTaskSpec[] desired;
				foreach (ref r; results)
				{
					auto key = sessionKey(r.scanRecord.key);
					if (key in currentKnownSessions)
						continue;

					if (!r.hasMessages)
					{
						if (!r.fromCache && !r.metaReadFailed)
							host_.upsertSessionMetaCache(to!string(r.scanRecord.key.driver),
								r.scanRecord.key.profileRoot, r.scanRecord.key.sessionId,
								r.mtime, r.projectPath, r.title, false, r.ownerSessionId);
						continue;
					}

					enforce(r.title.length > 0, "Session with messages has no title: " ~ r.scanRecord.key.sessionId);

					if (!r.fromCache && !r.metaReadFailed)
						host_.upsertSessionMetaCache(to!string(r.scanRecord.key.driver),
							r.scanRecord.key.profileRoot, r.scanRecord.key.sessionId,
							r.mtime, r.projectPath, r.title, true, r.ownerSessionId);
					if (r.ownerSessionId.length)
						continue;

					desired ~= ImportableTaskSpec(
						r.projectPath,
						r.scanRecord.agentName,
						r.nativeTitle.length ? r.nativeTitle : r.title,
						r.mtime,
						r.scanRecord,
					);
					currentKnownSessions[key] = true;
				}
				commit = host_.reconcileImportableTasks(generation, desired);
			});
			if (commit !is null)
				commit();

			refreshVirtualProjects();
			host_.broadcastWorkspaces(workspacesInfo_);
			if (generation == scanGeneration_)
			{
				ImportFailure[] failures;
				foreach (ref group; groups)
				{
					auto key = groupKey(group.agent.driver, group.profile.root);
					if (auto reason = key in output.failedGroups)
						failures ~= ImportFailure(group.agent.driver, group.profile.root, *reason);
				}
				host_.reportImportFailures(failures);
				enumerationInFlight_ = false;
				updateScanStatus();
			}
		}, (Exception e) {
			if (generation != scanGeneration_)
				return;
			warningf("native session discovery scan failed: %s", e.msg);
			enumerationInFlight_ = false;
			updateScanStatus();
		}).except(&failFast).ignoreResult();
	}

	private Promise!DiscoveryScanOutput enrichSessionMetadata(DiscoveryGroup[] groups, DiscoveryScanOutput output)
	{
		return async({
			bool[string] requiresMetadata;
			foreach (ref group; groups)
				if (cast(NativeSessionMetadataAgent) group.agent !is null)
					requiresMetadata[groupKey(group.agent.driver, group.profile.root)] = true;

			size_t[][string] missing;
			foreach (i, ref record; output.records)
			{
				auto key = groupKey(record.scanRecord.key.driver, record.scanRecord.key.profileRoot);
				if (key in requiresMetadata && record.hasMessages && !record.metaReadFailed
					&& record.projectPath.length == 0)
					missing[key] ~= i;
			}

			Promise!(SessionMeta[string])[string] listings;
			foreach (ref group; groups)
			{
				auto key = groupKey(group.agent.driver, group.profile.root);
				if (key in missing)
					listings[key] = listSessionMetadata(key, group);
			}
			foreach (key, listing; listings)
			{
				try
				{
					auto metadata = listing.await;
					foreach (index; missing[key])
					{
						auto record = &output.records[index];
						if (auto native = record.scanRecord.key.sessionId in metadata)
						{
							record.projectPath = bestEffortProjectPathIdentity(native.projectPath);
							if (native.title.length)
								record.title = native.title;
							record.fromCache = false;
						}
					}
				}
				catch (Exception e)
					output.failedGroups[key] = e.msg;
			}
			output.records = output.records.filter!((ref record) {
				auto key = groupKey(record.scanRecord.key.driver, record.scanRecord.key.profileRoot);
				return key !in requiresMetadata || (key !in output.failedGroups
					&& (!record.hasMessages || record.projectPath.length > 0));
			}).array;
			return output;
		});
	}

	private Promise!(SessionMeta[string]) listSessionMetadata(string key, DiscoveryGroup group)
	{
		if (auto pending = key in metadataListings_)
			return *pending;

		auto listing = async({
			try
			{
				auto metadataAgent = cast(NativeSessionMetadataAgent) group.agent;
				auto resolved = host_.resolveCurrentNativeHistoryContext(group.agent, group.producingContexts[0]);
				enforce(resolved.profile.sameHistory(group.profile),
					"Native history profile changed before session discovery");
				auto lease = prepareProcessLaunch(resolved.sandbox, resolved.rule, resolved.profile,
					"", checkedAgentExecutable(group.agent, resolved.sandbox));
				scope (exit) lease.release();
				return metadataAgent.listNativeSessionMetadata(lease.launch).await;
			}
			catch (Exception e)
			{
				warningf("native session metadata unavailable for %s/%s: %s",
					to!string(group.agent.driver), group.profile.root, e.msg);
				throw new Exception("Agent '" ~ group.producingContexts[0].agentName ~ "': " ~ e.msg, e);
			}
		});
		metadataListings_[key] = listing;
		listing.finish({ metadataListings_.remove(key); }).ignoreResult();
		return listing;
	}

private:
	void failFast(Exception e)
	{
		onNextTick(socketManager, { throw e; });
	}

	void updateScanStatus()
	{
		auto active = discoveryInFlight_ || sessionEnumerationRequested_ || enumerationInFlight_;
		if (scanInProgress_ == active)
			return;
		scanInProgress_ = active;
		host_.broadcastScanStatus(active);
	}

	void refreshVirtualProjects()
	{
		foreach (ref wi; workspacesInfo_)
			wi.projects = wi.projects.filter!(p => !p.virtual_).array;
		workspacesInfo_ = workspacesInfo_
			.filter!(wi => wi.name != "" || wi.projects.length > 0)
			.array;
		injectVirtualProjects(discoveryWorkspaces_, host_.snapshotTasks());
		if (host_.workspaceMembershipChanged)
			host_.workspaceMembershipChanged();
	}

	void injectVirtualProjects(const(WorkspaceConfig)[] workspaces, DiscoveryTaskSnapshot[int] tasks)
	{
		bool[string] seen;
		string[] taskPaths;
		foreach (ref td; tasks)
			if (td.parentTid == 0 && td.projectPath.length > 0)
			{
				auto projectPath = bestEffortProjectPathIdentity(td.projectPath);
				if (projectPath !in seen)
				{
					seen[projectPath] = true;
					taskPaths ~= projectPath;
				}
			}

		bool[string] coveredPaths;
		foreach (ref wi; workspacesInfo_)
			foreach (ref pi; wi.projects)
				coveredPaths[bestEffortProjectPathIdentity(pi.path)] = true;

		string[] orphanedPaths;
		foreach (projectPath; taskPaths)
		{
			if (projectPath in coveredPaths)
				continue;

			bool matched = false;
			foreach (ref ws; workspaces)
			{
				auto wsRoot = bestEffortProjectPathIdentity(ws.root);
				if (TaskPathResolver.pathIsUnderRoot(projectPath, wsRoot))
				{
					matched = true;
					auto vp = ProjectInfo(discoveryProjectName(projectPath, wsRoot),
						projectPath, true, exists(projectPath));
					bool found = false;
					foreach (ref wi; workspacesInfo_)
						if (wi.name == ws.name)
						{
							wi.projects ~= vp;
							found = true;
							break;
						}
					if (!found)
						workspacesInfo_ ~= WorkspaceInfo(ws.name, [vp], ws.default_agent, ws.default_task_type);
				}
			}
			if (!matched)
				orphanedPaths ~= projectPath;
		}

		if (orphanedPaths.length == 0)
			return;

		WorkspaceInfo* synthWs = null;
		foreach (ref wi; workspacesInfo_)
			if (wi.name == "")
			{
				synthWs = &wi;
				break;
			}

		if (synthWs is null)
		{
			workspacesInfo_ ~= WorkspaceInfo("", null, "", "", WorkspaceDiscoveryState.ready);
			synthWs = &workspacesInfo_[$ - 1];
		}

		bool[string] synthCovered;
		foreach (ref pi; synthWs.projects)
			synthCovered[pi.path] = true;

		foreach (projectPath; orphanedPaths)
			if (projectPath !in synthCovered)
				synthWs.projects ~= ProjectInfo(projectPath, projectPath, true, exists(projectPath));
	}

	DiscoveryGroup[] buildDiscoveryGroups()
	{
		import std.algorithm : sort;

		auto contexts = host_.snapshotNativeHistoryContexts();
		contexts.sort!((a, b) {
			if (a.agentName != b.agentName)
				return a.agentName < b.agentName;
			if (a.workspaceName != b.workspaceName)
				return a.workspaceName < b.workspaceName;
			return a.projectDir < b.projectDir;
		});
		DiscoveryCandidate[] candidates;
		foreach (ref context; contexts)
		{
			auto agent = host_.tryConfiguredAgent(context.agentName);
			if (agent is null)
				continue;
			try
				candidates ~= DiscoveryCandidate(context, agent,
					host_.resolveCurrentNativeHistoryContext(agent, context));
			catch (Exception e)
				warningf("native session discovery skipped %s/%s: %s", context.agentName,
					context.workspaceName, e.msg);
		}
		candidates.sort!((a, b) {
			if (a.resolved.profile.driver != b.resolved.profile.driver)
				return a.resolved.profile.driver < b.resolved.profile.driver;
			if (a.resolved.profile.root != b.resolved.profile.root)
				return a.resolved.profile.root < b.resolved.profile.root;
			if (a.context.agentName != b.context.agentName)
				return a.context.agentName < b.context.agentName;
			return a.context.workspaceName < b.context.workspaceName;
		});
		DiscoveryGroup[] groups;
		foreach (ref candidate; candidates)
		{
			if (groups.length == 0
				|| groups[$ - 1].agent.driver != candidate.resolved.profile.driver
				|| groups[$ - 1].profile.root != candidate.resolved.profile.root)
			{
				groups ~= DiscoveryGroup(candidate.agent, candidate.resolved.profile,
					candidate.context.agentName, [candidate.context]);
			}
			else
				groups[$ - 1].producingContexts ~= candidate.context;
		}
		return groups;
	}

	bool scanRecordStillCurrent(const ref ImportableScanRecord record)
	{
		foreach (ref context; record.producingContexts)
		{
			auto agent = host_.tryConfiguredAgent(context.agentName);
			if (agent is null)
				continue;
			try
			{
				auto resolved = host_.resolveCurrentNativeHistoryContext(agent, context);
				if (resolved.profile.driver == record.key.driver
					&& resolved.profile.root == record.key.profileRoot
					&& isAbsolute(record.discovered.exactHistoryPath)
					&& exists(record.discovered.exactHistoryPath)
					&& isFile(record.discovered.exactHistoryPath))
				{
					auto file = File(record.discovered.exactHistoryPath, "r");
					return true;
				}
			}
			catch (Exception)
			{
			}
		}
		return false;
	}

	static bool[string] knownNativeSessionKeys(NativeSessionOwners owners)
	{
		bool[string] known;
		foreach (key, tid; owners)
			known[sessionKey(key)] = true;
		return known;
	}

	static Promise!DiscoveryScanOutput runScanAsync(DiscoveryScanInput input)
	{
		return threadAsync({
			DiscoveryScanOutput output;
			foreach (ref group; input.groups)
			{
				auto key = groupKey(group.agent.driver, group.profile.root);
				DiscoveredSession[] discovered;
				string[string] names;
				try
				{
					discovered = group.agent.enumerateAllSessions(group.profile);
					names = group.agent.readSessionNames(group.profile);
				}
				catch (Exception e)
				{
					warningf("enumerateSessions: error enumerating %s/%s: %s",
						to!string(group.agent.driver), group.profile.root, e.msg);
					output.failedGroups[key] = e.msg;
					continue;
				}

				ScannedSessionRecord[] groupResults;
				foreach (ref discoveredSession; discovered)
				{
					auto nativeKey = NativeSessionKey(group.agent.driver, group.profile.root,
						discoveredSession.sessionId);
					auto compositeKey = sessionKey(nativeKey);
					if (compositeKey in input.knownSessionKeys)
						continue;
					try
					{
						auto cachedp = compositeKey in input.cacheMap;
						ScannedSessionRecord record;
						record.scanRecord = ImportableScanRecord(nativeKey, discoveredSession,
							group.importAgentName, group.producingContexts, input.scanGeneration);
						record.mtime = discoveredSession.mtime;
						if (cachedp !is null && cachedp.mtime == discoveredSession.mtime)
						{
							record.title = cachedp.title;
							record.projectPath = cachedp.projectPath;
							record.hasMessages = cachedp.hasMessages;
							record.ownerSessionId = cachedp.ownerSessionId;
							record.fromCache = true;
						}
						else
						{
							try
							{
								auto meta = group.agent.readSessionMeta(discoveredSession);
								record.title = meta.title;
								record.projectPath = meta.projectPath;
								record.hasMessages = meta.hasMessages;
								record.ownerSessionId = meta.ownerSessionId;
							}
							catch (Exception e)
							{
								warningf("enumerateSessions: error reading meta for %s/%s: %s",
									to!string(group.agent.driver), discoveredSession.sessionId, e.msg);
								record.title = "(preview failed)";
								record.metaReadFailed = true;
							}
						}
						if (!record.metaReadFailed)
							record.nativeTitle = names.get(discoveredSession.sessionId, null);
						record.projectPath = bestEffortProjectPathIdentity(record.projectPath);
						groupResults ~= record;
					}
					catch (Exception e)
					{
						warningf("native session discovery skipped %s/%s: %s",
							to!string(group.agent.driver), group.profile.root, e.msg);
						output.failedGroups[key] = e.msg;
						break;
					}
				}
				if (key !in output.failedGroups)
					output.records ~= groupResults;
			}
			return output;
		});
	}

	package(cydo) static string groupKey(AgentDriver driver, string profileRoot)
	{
		return to!string(driver) ~ "\0" ~ profileRoot;
	}

	static string groupKey(string driverName, string profileRoot)
	{
		return driverName ~ "\0" ~ profileRoot;
	}

	package(cydo) static string sessionKey(const ref NativeSessionKey key)
	{
		return groupKey(key.driver, key.profileRoot) ~ "\0" ~ key.sessionId;
	}

	package(cydo) static string sessionKey(string driverName, string profileRoot, string sessionId)
	{
		return groupKey(driverName, profileRoot) ~ "\0" ~ sessionId;
	}
}

version (unittest)
private ResolvedNativeHistoryContext testResolvedNativeHistoryContext(
	Agent agent, const ref ConfiguredNativeHistoryContext context)
{
	import cydo.runtime.launch.types : ResolvedSandbox;

	return ResolvedNativeHistoryContext(agent, ResolvedSandbox.init,
		agent.nativeHistoryRule, NativeHistoryProfile(agent.driver,
			"/tmp/cydo-discovery-test-profile-" ~ context.agentName));
}

version (unittest)
private ScannedSessionRecord testScannedSession(string root, Agent agent, string agentName,
	string sessionId, long mtime, string title,
	string projectPath, bool hasMessages = true, string nativeTitle = null)
{
	import std.file : write;

	auto context = ConfiguredNativeHistoryContext(agentName, "", "", false);
	auto resolved = testResolvedNativeHistoryContext(agent, context);
	auto historyPath = buildPath(root, sessionId ~ ".jsonl");
	write(historyPath, "{}\n");
	auto discovered = DiscoveredSession(sessionId, mtime, historyPath);
	auto record = ImportableScanRecord(NativeSessionKey(agent.driver,
		resolved.profile.root, sessionId), discovered, agentName, [context], 1);
	return ScannedSessionRecord(record, mtime, title, projectPath,
		false, hasMessages, false, nativeTitle);
}

version (unittest)
private DiscoveryScanOutput testScanOutput(ScannedSessionRecord[] records)
{
	DiscoveryScanOutput output;
	output.records = records;
	return output;
}

version (unittest)
{
	import cydo.runtime.config : WorkspaceConfig;

	private CydoConfig testDiscoveryConfig(WorkspaceConfig[] workspaces)
	{
		import configy.attributes : SetInfo;

		CydoConfig config;
		config.sandbox.isolate_filesystem = SetInfo!bool(false);
		config.sandbox.isolate_processes = SetInfo!bool(false);
		config.sandbox.isolate_environment = SetInfo!bool(false);
		config.workspaces = workspaces;
		return config;
	}

	private class WorkspaceDiscoveryTest
	{
		DiscoveryTaskSnapshot[int] tasks;
		WorkspaceDiscoveryJob[][] jobs;
		Promise!(WorkspaceDiscoveryOutcome[])[] discoveries;
		Promise!DiscoveryScanOutput[] enumerations;
		WorkspaceInfo[][] broadcasts;
		string[string][] failures;
		bool[] scanStatuses;
		string[] events;
		DiscoveryService service;

		this(Promise!(WorkspaceDiscoveryOutcome[]) delegate(WorkspaceDiscoveryJob[]) runner = null)
		{
			if (runner is null)
				runner = (WorkspaceDiscoveryJob[] batch) {
					jobs ~= batch;
					auto completion = new Promise!(WorkspaceDiscoveryOutcome[]);
					discoveries ~= completion;
					return completion;
				};
			service = new DiscoveryService(DiscoveryServiceHost(
				admitProjects: paths => resolve(),
				snapshotTasks: () => tasks,
				snapshotNativeSessionOwners: (const ref NativeSessionCandidates) => NativeSessionOwners.init,
				snapshotNativeHistoryContexts: () => (ConfiguredNativeHistoryContext[]).init,
				loadSessionMetaCache: () => (Persistence.CacheRow[]).init,
				withMutationTransaction: (scope void delegate() work) { work(); },
				reconcileImportableTasks: (ulong, ImportableTaskSpec[]) => ImportableReconciliationCommit.init,
				broadcastWorkspaces: (WorkspaceInfo[] workspaces) {
					broadcasts ~= workspaces.dup;
					events ~= "workspaces";
				},
				broadcastScanStatus: (bool active) { scanStatuses ~= active; },
				reportImportFailures: (ImportFailure[]) {},
				workspacesDiscovered: () { events ~= "discovered"; },
				reportDiscoveryFailures: (string[string] errors) {
					failures ~= errors;
					events ~= "failures";
				},
			), (DiscoveryScanInput) {
				events ~= "enumerate";
				auto completion = new Promise!DiscoveryScanOutput;
				enumerations ~= completion;
				return completion;
			}, runner);
		}
	}
}

@("Refresh publishes pending virtual projects and enumerates after discovery")
unittest
{
	auto scratch = TestDir("discovery-startup");
	auto ws1 = buildPath(scratch.path, "one");
	auto ws2 = buildPath(scratch.path, "two");
	auto path1 = buildPath(ws1, "project");
	auto path2 = buildPath(ws2, "another");
	auto test = new WorkspaceDiscoveryTest;
	test.tasks[1] = DiscoveryTaskSnapshot(1, 0, path1);
	auto initialConfig = testDiscoveryConfig([
		WorkspaceConfig(name: "one", root: ws1),
		WorkspaceConfig(name: "two", root: ws2),
	]);
	test.service.refresh(initialConfig);

	assert(test.service.workspacesInfo == [
		WorkspaceInfo("one", [ProjectInfo("project", path1, true, false)], "", "",
			WorkspaceDiscoveryState.pending),
		WorkspaceInfo("two", null, "", "", WorkspaceDiscoveryState.pending),
	]);
	assert(test.events.length == 0);
	assert(test.enumerations.length == 0);
	assert(test.scanStatuses == [true]);

	auto project1 = ProjectInfo("project", path1, false, true);
	auto project2 = ProjectInfo("another", path2, false, true);
	test.discoveries[0].fulfill([
		WorkspaceDiscoveryOutcome("one", true, "", [project1]),
		WorkspaceDiscoveryOutcome("two", true, "", [project2]),
	]);
	socketManager.loop();

	auto ready = [
		WorkspaceInfo("one", [project1], "", "", WorkspaceDiscoveryState.ready),
		WorkspaceInfo("two", [project2], "", "", WorkspaceDiscoveryState.ready),
	];
	assert(test.service.workspacesInfo == ready);
	assert(test.broadcasts == [ready]);
	assert(test.events == ["failures", "workspaces", "discovered", "enumerate"]);
	assert(test.enumerations.length == 1);
	assert(test.service.scanInProgress && test.scanStatuses == [true]);

	test.enumerations[0].fulfill(DiscoveryScanOutput.init);
	socketManager.loop();
	assert(!test.service.scanInProgress && test.scanStatuses == [true, false]);
}

@("A persisted project at the workspace root keeps its name when discovery settles")
unittest
{
	import cydo.workflow.discovery.scanner : discoverProjects;
	import std.file : mkdirRecurse;
	import std.path : baseName;

	auto scratch = TestDir("discovery-root-project");
	auto root = buildPath(scratch.path, "checkout");
	mkdirRecurse(buildPath(root, ".git"));
	auto workspace = WorkspaceConfig(name: "local", root: root);
	auto test = new WorkspaceDiscoveryTest;
	test.tasks[1] = DiscoveryTaskSnapshot(1, 0, root);
	auto config = testDiscoveryConfig([workspace]);
	test.service.discoverWorkspaces(config);

	auto discovered = discoverProjects(root, workspace.name, workspace.exclude,
		workspace.project_discovery);
	assert(discovered.length == 1 && discovered[0].path == root);
	assert(discovered[0].name == baseName(root));
	assert(test.service.workspacesInfo == [
		WorkspaceInfo(workspace.name, [ProjectInfo(discovered[0].name, root, true, true)],
			"", "", WorkspaceDiscoveryState.pending),
	]);

	auto project = ProjectInfo(discovered[0].name, root, false, true);
	test.discoveries[0].fulfill([WorkspaceDiscoveryOutcome(workspace.name, true, "", [project])]);
	socketManager.loop();
	assert(test.service.workspacesInfo == [
		WorkspaceInfo(workspace.name, [project], "", "", WorkspaceDiscoveryState.ready),
	]);
}

@("Discovery publishes outcomes by workspace name after the current rows are reordered and filtered")
unittest
{
	auto scratch = TestDir("discovery-reordered");
	auto one = WorkspaceConfig(name: "one", root: buildPath(scratch.path, "one"));
	auto two = WorkspaceConfig(name: "two", root: buildPath(scratch.path, "two"));
	auto omitted = WorkspaceConfig(name: "omitted", root: buildPath(scratch.path, "omitted"));
	auto orphan = buildPath(scratch.path, "orphan");
	auto test = new WorkspaceDiscoveryTest;
	test.tasks[1] = DiscoveryTaskSnapshot(1, 0, orphan);
	auto config = testDiscoveryConfig([one, two, omitted]);
	test.service.discoverWorkspaces(config);
	assert(test.service.workspacesInfo.length == 4);
	auto synthetic = test.service.workspacesInfo[3];
	assert(synthetic.name == "" && synthetic.projects == [ProjectInfo(orphan, orphan, true, false)]);
	test.service.workspacesInfo = [
		synthetic, test.service.workspacesInfo[1], test.service.workspacesInfo[0],
	];

	auto project = ProjectInfo("repo", buildPath(one.root, "repo"), false, true);
	test.discoveries[0].fulfill([
		WorkspaceDiscoveryOutcome("two", false, "scan failed"),
		WorkspaceDiscoveryOutcome("omitted", true),
		WorkspaceDiscoveryOutcome("one", true, "", [project]),
	]);
	socketManager.loop();

	auto expected = [
		WorkspaceInfo("two", null, "", "", WorkspaceDiscoveryState.failed),
		WorkspaceInfo("one", [project], "", "", WorkspaceDiscoveryState.ready),
		synthetic,
	];
	assert(test.service.workspacesInfo == expected);
	assert(test.broadcasts == [expected]);
	assert(test.failures == [["two": "scan failed"]]);
}

@("A stale discovery cannot publish its projects or errors")
unittest
{
	auto scratch = TestDir("discovery-supersession");
	auto test = new WorkspaceDiscoveryTest;
	auto other = WorkspaceConfig(name: "other", root: buildPath(scratch.path, "other"));
	auto initialConfig = testDiscoveryConfig([
		WorkspaceConfig(name: "ws", root: scratch.path, default_agent: "claude"),
		other,
	]);
	test.service.discoverWorkspaces(initialConfig);
	auto updatedConfig = testDiscoveryConfig([
		WorkspaceConfig(name: "ws", root: scratch.path, default_agent: "codex"),
		other,
	]);
	test.service.discoverWorkspaces(updatedConfig);

	auto project = ProjectInfo("current", buildPath(scratch.path, "current"), false, true);
	test.discoveries[1].fulfill([
		WorkspaceDiscoveryOutcome("ws", true, "", [project]),
		WorkspaceDiscoveryOutcome("other", true),
	]);
	socketManager.loop();

	auto ready = [
		WorkspaceInfo("ws", [project], "codex", "", WorkspaceDiscoveryState.ready),
		WorkspaceInfo("other", null, "", "", WorkspaceDiscoveryState.ready),
	];
	assert(test.service.workspacesInfo == ready);
	assert(test.broadcasts == [ready]);
	assert(test.failures.length == 1 && test.failures[0].length == 0);

	auto stale = ProjectInfo("old", buildPath(scratch.path, "old"), false, true);
	test.discoveries[0].fulfill([
		WorkspaceDiscoveryOutcome("ws", true, "", [stale]),
		WorkspaceDiscoveryOutcome("other", false, "stale failure"),
	]);
	socketManager.loop();
	assert(test.service.workspacesInfo == ready);
	assert(test.broadcasts == [ready]);
	assert(test.events == ["failures", "workspaces", "discovered"]);
	assert(test.enumerations.length == 0);
}

@("Reload inherits a refresh's enumeration in either discovery completion order")
unittest
{
	auto scratch = TestDir("discovery-reload");
	auto config = testDiscoveryConfig([WorkspaceConfig(name: "ws", root: scratch.path)]);
	auto outcome = [WorkspaceDiscoveryOutcome("ws", true)];
	foreach (reloadFirst; [false, true])
	{
		auto test = new WorkspaceDiscoveryTest;
		test.service.refresh(config);
		test.service.discoverWorkspaces(config);
		assert(test.enumerations.length == 0 && test.scanStatuses == [true]);

		if (!reloadFirst)
		{
			test.discoveries[0].fulfill(outcome);
			socketManager.loop();
			assert(test.enumerations.length == 0);
			assert(test.events.length == 0);
			assert(test.service.scanInProgress && test.scanStatuses == [true]);
		}

		test.discoveries[1].fulfill(outcome);
		socketManager.loop();
		assert(test.enumerations.length == 1);
		assert(test.service.scanInProgress && test.scanStatuses == [true]);

		if (reloadFirst)
		{
			test.discoveries[0].fulfill(outcome);
			socketManager.loop();
			assert(test.enumerations.length == 1);
			assert(test.service.scanInProgress && test.scanStatuses == [true]);
		}

		test.enumerations[0].fulfill(DiscoveryScanOutput.init);
		socketManager.loop();
		assert(test.events == ["failures", "workspaces", "discovered", "enumerate", "workspaces"]);
		assert(!test.service.scanInProgress && test.scanStatuses == [true, false]);
	}
}

@("Rescan preserves results only for an unchanged workspace")
unittest
{
	auto scratch = TestDir("discovery-rescan");
	auto retained = WorkspaceConfig(name: "retained", root: buildPath(scratch.path, "retained"));
	auto moved = WorkspaceConfig(name: "moved", root: buildPath(scratch.path, "old-root"));
	auto removed = WorkspaceConfig(name: "removed", root: buildPath(scratch.path, "removed"));
	auto added = WorkspaceConfig(name: "added", root: buildPath(scratch.path, "added"));
	auto test = new WorkspaceDiscoveryTest;
	auto initialConfig = testDiscoveryConfig([retained, moved, removed]);
	test.service.discoverWorkspaces(initialConfig);

	auto retainedProject = ProjectInfo("repo", buildPath(retained.root, "repo"), false, true);
	auto movedProject = ProjectInfo("repo", buildPath(moved.root, "repo"), false, true);
	test.discoveries[0].fulfill([
		WorkspaceDiscoveryOutcome("retained", true, "", [retainedProject]),
		WorkspaceDiscoveryOutcome("moved", true, "", [movedProject]),
		WorkspaceDiscoveryOutcome("removed", true),
	]);
	socketManager.loop();

	moved.root = buildPath(scratch.path, "new-root");
	auto updatedConfig = testDiscoveryConfig([retained, moved, added]);
	test.service.discoverWorkspaces(updatedConfig);
	assert(test.service.workspacesInfo == [
		WorkspaceInfo("retained", [retainedProject], "", "", WorkspaceDiscoveryState.ready),
		WorkspaceInfo("moved", null, "", "", WorkspaceDiscoveryState.pending),
		WorkspaceInfo("added", null, "", "", WorkspaceDiscoveryState.pending),
	]);
	assert(test.broadcasts.length == 1);
	test.discoveries[1].fulfill([
		WorkspaceDiscoveryOutcome("retained", true),
		WorkspaceDiscoveryOutcome("moved", true),
		WorkspaceDiscoveryOutcome("added", true),
	]);
	socketManager.loop();
}

@("Workspace settlement waits for the current pending workspace")
unittest
{
	auto scratch = TestDir("discovery-settlement");
	auto test = new WorkspaceDiscoveryTest;
	auto config = testDiscoveryConfig([WorkspaceConfig(name: "ws", root: scratch.path)]);
	test.service.discoverWorkspaces(config);

	size_t settled;
	test.service.workspacesSettled().then(() { ++settled; }).ignoreResult();
	test.service.workspacesSettled().then(() { ++settled; }).ignoreResult();
	socketManager.loop();
	assert(settled == 0);

	test.service.discoverWorkspaces(config);
	test.discoveries[0].fulfill([WorkspaceDiscoveryOutcome("ws", true)]);
	socketManager.loop();
	assert(settled == 0);

	test.discoveries[1].fulfill([WorkspaceDiscoveryOutcome("ws", true)]);
	socketManager.loop();
	assert(settled == 2);

	test.service.discoverWorkspaces(config);
	test.service.workspacesSettled().then(() { ++settled; }).ignoreResult();
	assert(settled == 2);
	socketManager.loop();
	assert(settled == 3);
	test.discoveries[2].fulfill([WorkspaceDiscoveryOutcome("ws", true)]);
	socketManager.loop();
}

@("Workspace lookup waits again when a replacement scan starts before its continuation")
unittest
{
	auto scratch = TestDir("discovery-lookup-reload");
	auto workspace = WorkspaceConfig(name: "ws", root: scratch.path);
	auto test = new WorkspaceDiscoveryTest;
	auto initialConfig = testDiscoveryConfig([workspace]);
	test.service.discoverWorkspaces(initialConfig);

	size_t lookups;
	ProjectInfo[] result;
	test.service.afterWorkspacesSettled!(ProjectInfo[])(() {
		++lookups;
		return resolve(test.service.workspacesInfo[0].projects);
	}).then((ProjectInfo[] projects) { result = projects; }).ignoreResult();
	socketManager.loop();
	assert(lookups == 0);

	auto oldProject = ProjectInfo("repo", buildPath(workspace.root, "repo"), false, true);
	// Run after the first scan publishes its results but before the lookup continuation.
	auto workspacesDiscovered = test.service.host_.workspacesDiscovered;
	test.service.host_.workspacesDiscovered = () {
		workspacesDiscovered();
		test.service.host_.workspacesDiscovered = workspacesDiscovered;
		onNextTick(socketManager, {
			assert(test.service.workspacesInfo[0].discovery == WorkspaceDiscoveryState.ready);
			workspace.root = buildPath(scratch.path, "replacement");
			auto updatedConfig = testDiscoveryConfig([workspace]);
			test.service.discoverWorkspaces(updatedConfig);
		});
	};
	test.discoveries[0].fulfill([WorkspaceDiscoveryOutcome("ws", true, "", [oldProject])]);
	socketManager.loop();
	assert(test.service.workspacesInfo[0].discovery == WorkspaceDiscoveryState.pending);
	assert(lookups == 0, "Lookup started while the replacement scan was pending");
	assert(result is null);

	auto newProject = ProjectInfo("repo", buildPath(workspace.root, "repo"), false, true);
	test.discoveries[1].fulfill([WorkspaceDiscoveryOutcome("ws", true, "", [newProject])]);
	socketManager.loop();
	assert(lookups == 1);
	assert(result == [newProject]);
}

@("Workspace lookup runs asynchronously when discovery is already settled")
unittest
{
	auto test = new WorkspaceDiscoveryTest;
	bool started;
	int result;
	test.service.afterWorkspacesSettled!int(() {
		started = true;
		return resolve(42);
	}).then((int value) { result = value; }).ignoreResult();
	assert(!started);
	socketManager.loop();
	assert(started);
	assert(result == 42);
}

@("Closing during refresh suppresses completion callbacks and enumeration")
unittest
{
	auto scratch = TestDir("discovery-close");
	auto test = new WorkspaceDiscoveryTest;
	auto config = testDiscoveryConfig([WorkspaceConfig(name: "ws", root: scratch.path)]);
	test.service.refresh(config);
	assert(test.scanStatuses == [true]);
	test.service.close();
	test.discoveries[0].fulfill([WorkspaceDiscoveryOutcome("ws", false, "late failure")]);
	socketManager.loop();

	assert(test.events.length == 0);
	assert(test.scanStatuses == [true]);
	assert(test.enumerations.length == 0);
	assert(test.service.workspacesInfo[0].discovery == WorkspaceDiscoveryState.pending);
}

version (linux)
@("Workspace discovery starts its command in a new session")
unittest
{
	import core.sys.posix.unistd : getsid;
	import std.conv : octal;
	import std.file : readText, setAttributes, write;
	import std.string : split;

	import cydo.foundation.platform.process : resolveSpawnExecutable;
	import cydo.foundation.testing : ScopedEnv;

	auto scratch = TestDir("discovery-session");
	auto observation = buildPath(scratch.path, "session");
	auto wrapper = buildPath(scratch.path, "env");
	// Observe the first process in the rendered command, before any sandbox
	// setup. Return an empty discover result so the service completes normally.
	// The wrapper replaces PATH, so name its tools absolutely.
	auto sed = resolveSpawnExecutable("sed");
	auto tr = resolveSpawnExecutable("tr");
	write(wrapper, "#!/bin/sh\n" ~ q"SH
[ "$1" = -C ] && [ "$2" = / ] &&
	[ "$3" = "${12}" ] && [ "$4" = sandbox-init ] && [ "$5" = --exec-status-fd ] &&
	[ "$7" = --env-fd ] && [ "$9" = --open-file-limit ] && [ "${11}" = -- ] &&
	[ "${13}" = discover ] || exit 1
IFS=' ' read -r pid comm state ppid pgid sid rest < /proc/self/stat || exit 1
SH" ~ "observation=$(" ~ sed ~ ` -z -n 's/^CYDO_DISCOVERY_OBSERVATION=//p' "/proc/self/fd/$8" | `
		~ tr ~ ` -d '\0')` ~ "\n" ~ q"SH
printf '%s %s\n' "$pid" "$sid" > "$observation" || exit 1
printf '[]\n'
SH");
	setAttributes(wrapper, octal!700);
	auto env = ScopedEnv(["PATH": scratch.path]);

	auto config = testDiscoveryConfig([WorkspaceConfig(name: "session-test", root: scratch.path)]);
	config.sandbox.env["CYDO_DISCOVERY_OBSERVATION"] = observation;

	string[string] reportedErrors;
	size_t reports;
	DiscoveryTaskSnapshot[int] tasks;
	auto service = new DiscoveryService(DiscoveryServiceHost(
		admitProjects: paths => resolve(),
		snapshotTasks: () => tasks,
		snapshotNativeSessionOwners: (const ref NativeSessionCandidates) => NativeSessionOwners.init,
		broadcastWorkspaces: (WorkspaceInfo[]) {},
		broadcastScanStatus: (bool) {},
		reportImportFailures: (ImportFailure[]) {},
		workspacesDiscovered: () {},
		reportDiscoveryFailures: (string[string] errors) {
			++reports;
			reportedErrors = errors;
		},
	));
	service.discoverWorkspaces(config);
	socketManager.loop();
	assert(reports == 1 && reportedErrors.length == 0, reportedErrors.to!string);
	assert(service.workspacesInfo[0].discovery == WorkspaceDiscoveryState.ready);

	auto ids = readText(observation).split;
	assert(ids.length == 2);
	auto childPid = ids[0].to!int;
	auto childSession = ids[1].to!int;
	auto parentSession = getsid(0);
	assert(parentSession > 0);
	assert(childSession == childPid && childSession != parentSession,
		format("Discovery PID %d has session %d (backend session %d)",
			childPid, childSession, parentSession));
}

version (linux)
@("Forced shutdown kills a running workspace discovery job and drains the process registry")
unittest
{
	import ae.net.asockets : onNextTick;
	import ae.sys.timing : setTimeout;
	import core.sys.posix.signal : SIGKILL;
	import core.time : msecs;
	import cydo.agent.process : closeAgentProcesses, killAllAgentProcesses, liveAgentProcesses,
		withAgentProcessRegistryForTest;
	import cydo.foundation.testing : FixtureReleaseGate, HangGuard;
	import std.file : exists;

	auto scratch = TestDir("discovery-shutdown");
	auto ready = buildPath(scratch.path, "ready");
	auto gate = new FixtureReleaseGate(buildPath(scratch.path, "release"));
	scope (exit) gate.dispose();
	withAgentProcessRegistryForTest({
		auto test = new WorkspaceDiscoveryTest((WorkspaceDiscoveryJob[] jobs) {
			assert(jobs.length == 1);
			jobs[0].launch = testLaunchVariant(jobs[0].launch,
			["/bin/sh", "-c", `exec "$@"`, "wrapper"]);
			jobs[0].argv = ["/bin/sh", "-c", q"SCRIPT
: > "$1" || exit 1
IFS= read -r release < "$2" || exit 2
printf '[]\n'
SCRIPT", "discover", ready, gate.path];
			return DiscoveryService.runDiscoveryAsync(jobs);
		});
		auto guard = HangGuard("running discovery and shutdown drain", {
			gate.release();
			killAllAgentProcesses();
		});
		scope (exit) guard.cancel();
		auto config = testDiscoveryConfig([WorkspaceConfig(name: "ws", root: scratch.path)]);
		test.service.discoverWorkspaces(config);

		size_t liveAtShutdown;
		bool drained, pendingBeforeKill;
		void shutdownWhenReady()
		{
			if (guard.fired())
				return;
			if (!exists(ready))
			{
				setTimeout(&shutdownWhenReady, 10.msecs);
				return;
			}
			liveAtShutdown = liveAgentProcesses().length;
			closeAgentProcesses().then({
				drained = true;
				gate.release();
				guard.cancel();
			}).ignoreResult();
			onNextTick(socketManager, {
				pendingBeforeKill = !drained;
				killAllAgentProcesses();
			});
		}
		shutdownWhenReady();
		socketManager.loop();

		guard.assertNotFired();
		assert(liveAtShutdown == 1 && pendingBeforeKill && drained);
		assert(liveAgentProcesses().length == 0);
		assert(test.service.workspacesInfo[0].discovery == WorkspaceDiscoveryState.failed);
		assert(test.failures == [["ws": format("exit %d: ", -SIGKILL)]]);
	});
}

@("Workspace preparation failure is reported without launching a job")
unittest
{
	import std.algorithm : canFind;

	auto workspace = WorkspaceConfig(name: "sandboxed", root: "relative-discovery-fixture",
		default_agent: "codex", default_task_type: "review");
	auto test = new WorkspaceDiscoveryTest;
	auto config = testDiscoveryConfig([workspace]);
	test.service.discoverWorkspaces(config);
	assert(test.jobs.length == 1 && test.jobs[0].length == 0);
	test.discoveries[0].fulfill(null);
	socketManager.loop();

	assert(test.service.workspacesInfo == [
		WorkspaceInfo("sandboxed", null, "codex", "review", WorkspaceDiscoveryState.failed),
	]);
	assert(test.failures.length == 1 && test.failures[0].length == 1);
	assert(test.failures[0]["sandboxed"].canFind("path must be absolute"));
}

@("Failed discovery removes previous projects and a successful rescan clears its notice")
unittest
{
	auto scratch = TestDir("discovery-failure");
	auto config = testDiscoveryConfig([WorkspaceConfig(name: "ws", root: scratch.path)]);
	auto test = new WorkspaceDiscoveryTest;
	auto project = ProjectInfo("repo", buildPath(scratch.path, "repo"), false, true);
	test.service.discoverWorkspaces(config);
	test.discoveries[0].fulfill([WorkspaceDiscoveryOutcome("ws", true, "", [project])]);
	socketManager.loop();
	assert(test.service.workspacesInfo[0].projects == [project]);

	test.service.discoverWorkspaces(config);
	test.discoveries[1].fulfill([WorkspaceDiscoveryOutcome("ws", false, "scan failed")]);
	socketManager.loop();
	assert(test.service.workspacesInfo == [
		WorkspaceInfo("ws", null, "", "", WorkspaceDiscoveryState.failed),
	]);
	assert(test.failures.length == 2 && test.failures[1] == ["ws": "scan failed"]);

	test.service.discoverWorkspaces(config);
	test.discoveries[2].fulfill([WorkspaceDiscoveryOutcome("ws", true, "", [project])]);
	socketManager.loop();
	assert(test.service.workspacesInfo == [
		WorkspaceInfo("ws", [project], "", "", WorkspaceDiscoveryState.ready),
	]);
	assert(test.failures.length == 3 && test.failures[2].length == 0);
}

@("Malformed discover JSON fails the workspace and reports the parser error")
unittest
{
	import std.exception : collectException;

	auto scratch = TestDir("discovery-json");
	auto parseError = collectException(parseJSON("{"));
	assert(parseError !is null);
	auto test = new WorkspaceDiscoveryTest((WorkspaceDiscoveryJob[] jobs) {
		assert(jobs.length == 1);
		jobs[0].launch = testLaunchVariant(jobs[0].launch,
			["/bin/sh", "-c", `exec "$@"`, "wrapper"]);
		jobs[0].argv = ["/bin/sh", "-c", "printf '{'"];
		return DiscoveryService.runDiscoveryAsync(jobs);
	});
	auto config = testDiscoveryConfig([
		WorkspaceConfig(name: "ws", root: scratch.path),
	]);
	test.service.discoverWorkspaces(config);
	socketManager.loop();

	assert(test.service.workspacesInfo == [
		WorkspaceInfo("ws", null, "", "", WorkspaceDiscoveryState.failed),
	]);
	assert(test.failures.length == 1 && test.failures[0] == ["ws": parseError.msg]);
}

@("Only root tasks contribute orphan virtual projects")
unittest
{
	auto test = new WorkspaceDiscoveryTest;
	auto scratch = TestDir("ds");
	auto other = buildPath(scratch.path, "other");
	auto worktree = buildPath(scratch.path, "worktree");
	test.tasks[1] = DiscoveryTaskSnapshot(1, 0, other);
	test.tasks[2] = DiscoveryTaskSnapshot(2, 1, worktree);

	auto config = CydoConfig.init;
	test.service.discoverWorkspaces(config);
	test.discoveries[0].fulfill(null);
	socketManager.loop();

	assert(test.service.workspacesInfo == [
		WorkspaceInfo("", [ProjectInfo(other, other, true, false)], "", "",
			WorkspaceDiscoveryState.ready),
	]);
}

@("Discovery excludes native sessions owned at scan start or reconciliation")
unittest
{
	import std.exception : assertNotThrown;
	import ae.net.asockets : socketManager;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;

	foreach (ownedAtStart; [true, false])
	{
		int createCount;
		int upsertCount;
		bool[] scanTransitions;
		int snapshotCount;

		NativeSessionOwners owners;
		CydoConfig config;
		AgentConfig workClaude;
		workClaude.driver = typeof(workClaude.driver)(AgentDriver.claude, true);
		config.agents["work-claude"] = workClaude;
		Agent agent = new ClaudeCodeAgent();
		auto sessionScratch = TestDir("ds");
		auto scanned = testScannedSession(sessionScratch.path, agent, "work-claude",
			"session-1", 1, "Imported", "");
		auto key = scanned.scanRecord.key;
		auto service = new DiscoveryService(
			DiscoveryServiceHost(
				admitProjects: paths => resolve(),
				snapshotNativeSessionOwners: (const ref NativeSessionCandidates) {
					snapshotCount++;
					return !ownedAtStart && snapshotCount == 1 ? NativeSessionOwners.init : owners;
				},
				snapshotTasks: () => (DiscoveryTaskSnapshot[int]).init,
				snapshotNativeHistoryContexts: () => ConfiguredNativeHistoryContext[].init,
				tryConfiguredAgent: (string agentName) => agentName == "work-claude"
					? agent : null,
				resolveCurrentNativeHistoryContext: (Agent actual,
					const ref ConfiguredNativeHistoryContext context) =>
					testResolvedNativeHistoryContext(actual, context),
				loadSessionMetaCache: () => Persistence.CacheRow[].init,
				withMutationTransaction: (scope void delegate() work) => work(),
				reconcileImportableTasks: (ulong scanGeneration,
					ImportableTaskSpec[] desired) {
					createCount += desired.length;
					return ImportableReconciliationCommit.init;
				},
				broadcastWorkspaces: (WorkspaceInfo[] workspaces) {},
				broadcastScanStatus: (bool active) {
					scanTransitions ~= active;
				},
				reportImportFailures: (ImportFailure[]) {},
				deleteSessionMetaCacheEntry: (string driverName, string profileRoot,
					string sessionId) {},
				deleteSessionMetaCacheGroup: (string driverName, string profileRoot) {},
				upsertSessionMetaCache: (string driverName, string profileRoot,
					string sessionId, long mtime, string projectPath, string title,
					bool hasMessages, string ownerSessionId) {
					upsertCount++;
				},
			),
			(DiscoveryScanInput input) {
				assert(((DiscoveryService.sessionKey(key) in input.knownSessionKeys) !is null)
					== ownedAtStart);
				return resolve(testScanOutput([scanned]));
			},
		);

		owners[key] = 1;

		service.enumerateSessions();
		socketManager.loop().assertNotThrown;

		assert(createCount == 0,
			"enumerateSessions must exclude sessions already owned by a task");
		assert(upsertCount == 0,
			"enumerateSessions must not upsert cache rows for sessions already owned by a task");
		assert(snapshotCount >= 2, "enumerateSessions must snapshot tasks again after scan");
		assert(scanTransitions == [true, false]);
	}
}

unittest
{
	import ae.net.asockets : socketManager;
	import std.file : exists, mkdirRecurse, rmdirRecurse, symlink;
	import std.path : buildPath;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;

	auto scratch = TestDir("ds");
	auto root = buildPath(scratch.path, "cydo-discovery-project-path-unittest");
	scope (exit)
		if (exists(root))
			rmdirRecurse(root);
	auto project = buildPath(root, "project");
	auto projectLink = buildPath(root, "project-link");
	auto missing = buildPath(root, "missing", "project");
	mkdirRecurse(project);
	symlink(project, projectLink);

	ImportableTaskSpec[] imported;
	string[] cachedPaths;
	DiscoveryTaskSnapshot[int] tasks;
	Agent agent = new ClaudeCodeAgent();
	auto sessionScratch = TestDir("ds");
	auto sessionRoot = sessionScratch.path;
	auto service = new DiscoveryService(
		DiscoveryServiceHost(
			admitProjects: paths => resolve(),
			snapshotTasks: () => tasks,
			snapshotNativeSessionOwners: (const ref NativeSessionCandidates) => NativeSessionOwners.init,
			snapshotNativeHistoryContexts: () => ConfiguredNativeHistoryContext[].init,
			tryConfiguredAgent: (string agentName) => agentName == "claude" ? agent : null,
			resolveCurrentNativeHistoryContext: (Agent actual,
				const ref ConfiguredNativeHistoryContext context) =>
				testResolvedNativeHistoryContext(actual, context),
			loadSessionMetaCache: () => Persistence.CacheRow[].init,
			withMutationTransaction: (scope void delegate() work) => work(),
			reconcileImportableTasks: (ulong scanGeneration,
				ImportableTaskSpec[] desired) {
				imported ~= desired;
				return ImportableReconciliationCommit.init;
			},
			broadcastWorkspaces: (WorkspaceInfo[] workspaces) {},
			broadcastScanStatus: (bool active) {},
			reportImportFailures: (ImportFailure[]) {},
			deleteSessionMetaCacheEntry: (string driverName, string profileRoot,
				string sessionId) {},
			deleteSessionMetaCacheGroup: (string driverName, string profileRoot) {},
			upsertSessionMetaCache: (string driverName, string profileRoot,
				string sessionId, long mtime, string projectPath, string title,
				bool hasMessages, string ownerSessionId) { cachedPaths ~= projectPath; },
		),
		(DiscoveryScanInput input) => resolve(testScanOutput([
			testScannedSession(sessionRoot, agent, "claude", "existing", 1, "Existing",
				bestEffortProjectPathIdentity(projectLink)),
			testScannedSession(sessionRoot, agent, "claude", "missing", 1, "Missing", missing),
		])),
	);

	service.enumerateSessions();
	socketManager.loop();

	auto canonical = canonicalProjectPath(project);
	assert(imported.length == 2);
	assert(imported[0].projectPath == canonical);
	assert(cachedPaths[0] == canonical);
	assert(imported[1].projectPath == bestEffortProjectPathIdentity(missing));
	assert(cachedPaths[1] == bestEffortProjectPathIdentity(missing));
}

@("Virtual projects deduplicate symlink aliases")
unittest
{
	import std.file : exists, mkdirRecurse, rmdirRecurse, symlink;
	import std.path : buildPath;

	auto scratch = TestDir("ds");
	auto root = buildPath(scratch.path, "cydo-discovery-virtual-project-path-unittest");
	scope (exit)
		if (exists(root))
			rmdirRecurse(root);
	auto project = buildPath(root, "project");
	auto projectLink = buildPath(root, "project-link");
	mkdirRecurse(project);
	symlink(project, projectLink);

	DiscoveryTaskSnapshot[int] tasks;
	tasks[1] = DiscoveryTaskSnapshot(1, 0, project);
	tasks[2] = DiscoveryTaskSnapshot(2, 0, projectLink);
	auto test = new WorkspaceDiscoveryTest;
	test.tasks = tasks;
	auto config = CydoConfig.init;
	test.service.discoverWorkspaces(config);
	test.discoveries[0].fulfill(null);
	socketManager.loop();
	assert(test.service.workspacesInfo.length == 1);
	assert(test.service.workspacesInfo[0].discovery == WorkspaceDiscoveryState.ready);
	assert(test.service.workspacesInfo[0].projects.length == 1);
	auto projectInfo = test.service.workspacesInfo[0].projects[0];
	assert(projectInfo.virtual_ && projectInfo.path == canonicalProjectPath(project));
}

unittest
{
	import std.exception : assertNotThrown;
	import ae.net.asockets : socketManager;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;

	int createCount;

	NativeSessionOwners owners;
	CydoConfig config;
	AgentConfig claude;
	claude.driver = typeof(claude.driver)(AgentDriver.claude, true);
	config.agents["claude"] = claude;
	Agent agent = new ClaudeCodeAgent();

	auto sessionScratch = TestDir("ds");
	auto sessionRoot = sessionScratch.path;
	auto service = new DiscoveryService(
		DiscoveryServiceHost(
			admitProjects: paths => resolve(),
			snapshotTasks: () => (DiscoveryTaskSnapshot[int]).init,
			snapshotNativeSessionOwners: (const ref NativeSessionCandidates) => owners,
			snapshotNativeHistoryContexts: () => ConfiguredNativeHistoryContext[].init,
			tryConfiguredAgent: (string agentName) =>
				agentName == "claude" || agentName == "work-claude" ? agent : null,
			resolveCurrentNativeHistoryContext: (Agent actual,
				const ref ConfiguredNativeHistoryContext context) =>
				testResolvedNativeHistoryContext(actual, context),
			loadSessionMetaCache: () => Persistence.CacheRow[].init,
			withMutationTransaction: (scope void delegate() work) => work(),
			reconcileImportableTasks: (ulong scanGeneration,
				ImportableTaskSpec[] desired) {
				createCount += desired.length;
				return ImportableReconciliationCommit.init;
			},
			broadcastWorkspaces: (WorkspaceInfo[] workspaces) {},
			broadcastScanStatus: (bool active) {},
			reportImportFailures: (ImportFailure[]) {},
			deleteSessionMetaCacheEntry: (string driverName, string profileRoot,
				string sessionId) {},
			deleteSessionMetaCacheGroup: (string driverName, string profileRoot) {},
			upsertSessionMetaCache: (string driverName, string profileRoot,
				string sessionId, long mtime, string projectPath, string title,
				bool hasMessages, string ownerSessionId) {},
		),
		(DiscoveryScanInput input) {
			return resolve(testScanOutput([
				testScannedSession(sessionRoot, agent, "claude", "session-1", 1, "Imported", ""),
			]));
		},
	);

	owners[NativeSessionKey(agent.driver, sessionRoot ~ "-managed", "session-1")] = 1;

	service.enumerateSessions();
	socketManager.loop().assertNotThrown;

	assert(createCount == 1,
		"sessions under a different resolved profile must remain importable");
}

unittest
{
	import ae.net.asockets : socketManager;
	import std.datetime.systime : SysTime;
	import std.file : exists, mkdirRecurse, rmdirRecurse, setTimes, write;
	import std.path : buildPath;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;

	auto scratch = TestDir("ds");
	auto root = buildPath(scratch.path, "cydo-discovery-duplicate-profile-unittest");
	scope (exit)
		if (exists(root))
			rmdirRecurse(root);
	auto firstProject = buildPath(root, "projects", "first");
	auto secondProject = buildPath(root, "projects", "second");
	mkdirRecurse(firstProject);
	mkdirRecurse(secondProject);
	enum sessionId = "same-session";
	auto oldPath = buildPath(firstProject, sessionId ~ ".jsonl");
	auto newPath = buildPath(secondProject, sessionId ~ ".jsonl");
	write(oldPath, "{}");
	write(newPath, "{}");
	auto older = SysTime.fromUnixTime(1_000_000);
	auto newer = SysTime.fromUnixTime(2_000_000);
	setTimes(oldPath, older, older);
	setTimes(newPath, newer, newer);

	Agent agent = new ClaudeCodeAgent();
	auto profile = NativeHistoryProfile(agent.driver, root);
	auto context = ConfiguredNativeHistoryContext("claude", "", "", false);
	DiscoveryScanInput input;
	input.groups = [DiscoveryGroup(agent, profile, "claude", [context])];

	bool completed;
	DiscoveryScanOutput output;
	DiscoveryService.runScanAsync(input).then((DiscoveryScanOutput result) {
		output = result;
		completed = true;
	}).ignoreResult();
	socketManager.loop();

	assert(completed);
	assert(output.records.length == 1);
	assert(output.records[0].scanRecord.key.sessionId == sessionId);
	assert(output.records[0].scanRecord.discovered.exactHistoryPath == newPath);
	assert(DiscoveryService.groupKey(agent.driver, root) !in output.failedGroups);
}

@("Discovery scans the native title of a Claude session")
unittest
{
	import ae.net.asockets : socketManager;
	import std.file : write;
	import std.path : buildPath;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;

	auto scratch = TestDir("ds");
	auto project = scratch.sub(buildPath("projects", "-some-project"));
	enum sessionId = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa";
	write(buildPath(project, sessionId ~ ".jsonl"),
		`{"type":"user","sessionId":"` ~ sessionId
		~ `","cwd":"/some/project","message":{"role":"user","content":"First message"}}` ~ "\n"
		~ `{"type":"custom-title","sessionId":"` ~ sessionId ~ `","customTitle":"Renamed session"}` ~ "\n");

	Agent agent = new ClaudeCodeAgent();
	auto profile = NativeHistoryProfile(agent.driver, scratch.path);
	auto context = ConfiguredNativeHistoryContext("claude", "", "", false);
	DiscoveryScanInput input;
	input.groups = [DiscoveryGroup(agent, profile, "claude", [context])];

	DiscoveryScanOutput output;
	DiscoveryService.runScanAsync(input).then((DiscoveryScanOutput result) {
		output = result;
	}).ignoreResult();
	socketManager.loop();

	assert(output.records.length == 1);
	assert(output.records[0].scanRecord.key.sessionId == sessionId);
	assert(output.records[0].title == "Renamed session");
	assert(output.records[0].hasMessages);
}

@("Discovery refreshes Codex session names on cache hits")
unittest
{
	import ae.net.asockets : socketManager;
	import std.file : append, write;
	import cydo.agent.drivers.codex : CodexAgent;
	import cydo.runtime.launch.types : ResolvedSandbox;

	auto scratch = TestDir("ds");
	auto sessions = scratch.sub(buildPath("sessions", "2026", "08", "06"));
	enum sessionId = "019fd6d2-f60f-7850-8924-e3566e56f9e6";
	auto rollout = buildPath(sessions, "rollout-2026-08-06T11-26-17-" ~ sessionId ~ ".jsonl");
	write(rollout,
		`{"timestamp":"2026-08-06T11:26:17Z","type":"session_meta","payload":{"id":"` ~ sessionId
		~ `","cwd":"/workspace"}}` ~ "\n"
		~ `{"timestamp":"2026-08-06T11:26:18Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"First message"}]}}` ~ "\n");
	auto index = buildPath(scratch.path, "session_index.jsonl");
	write(index, `{"id":"` ~ sessionId ~ `","thread_name":"Original name","updated_at":"2026-08-06T11:26:19Z"}` ~ "\n");

	Agent agent = new CodexAgent();
	auto profile = NativeHistoryProfile(agent.driver, scratch.path);
	auto context = ConfiguredNativeHistoryContext("codex", "", "", false);
	DiscoveryScanOutput scanned;
	ImportableTaskSpec[] imported;
	DiscoveryTaskSnapshot[int] tasks;
	Persistence.CacheRow[] cache;
	auto service = new DiscoveryService(DiscoveryServiceHost(
		admitProjects: paths => resolve(),
		snapshotTasks: () => tasks,
		snapshotNativeSessionOwners: (const ref NativeSessionCandidates) => NativeSessionOwners.init,
		snapshotNativeHistoryContexts: () => [context],
		tryConfiguredAgent: (string name) => name == "codex" ? agent : null,
		resolveCurrentNativeHistoryContext: (Agent actual,
			const ref ConfiguredNativeHistoryContext current) =>
			ResolvedNativeHistoryContext(actual, ResolvedSandbox.init,
				actual.nativeHistoryRule, profile),
		loadSessionMetaCache: () => cache,
		withMutationTransaction: (scope void delegate() work) => work(),
		reconcileImportableTasks: (ulong generation, ImportableTaskSpec[] desired) {
			imported = desired;
			return ImportableReconciliationCommit.init;
		},
		broadcastWorkspaces: (WorkspaceInfo[] workspaces) {},
		broadcastScanStatus: (bool active) {},
		reportImportFailures: (ImportFailure[]) {},
		upsertSessionMetaCache: (string driverName, string profileRoot, string id,
			long mtime, string projectPath, string title, bool hasMessages, string ownerSessionId) {
			cache ~= Persistence.CacheRow(driverName, profileRoot, id, mtime,
				projectPath, title, hasMessages, ownerSessionId);
		},
	), (DiscoveryScanInput input) {
		return DiscoveryService.runScanAsync(input).then((DiscoveryScanOutput result) {
			scanned = result;
			return result;
		});
	});

	service.enumerateSessions();
	socketManager.loop();

	assert(scanned.records.length == 1);
	assert(scanned.records[0].scanRecord.key.sessionId == sessionId);
	assert(scanned.records[0].nativeTitle == "Original name");
	assert(scanned.records[0].title == "First message");
	assert(!scanned.records[0].fromCache && scanned.records[0].hasMessages);
	assert(imported.length == 1 && imported[0].title == "Original name");
	assert(cache.length == 1 && cache[0].title == "First message");
	auto original = imported[0];

	append(index, `{"id":"` ~ sessionId ~ `","thread_name":"Renamed thread","updated_at":"2026-08-06T11:26:20Z"}` ~ "\n");
	service.enumerateSessions();
	socketManager.loop();

	assert(scanned.records.length == 1 && scanned.records[0].fromCache);
	assert(scanned.records[0].nativeTitle == "Renamed thread");
	assert(scanned.records[0].title == "First message");
	assert(imported.length == 1 && imported[0].title == "Renamed thread");
	assert(imported[0].scanRecord.key == original.scanRecord.key);
	assert(imported[0].scanRecord.discovered == original.scanRecord.discovered);
	assert(cache.length == 1 && cache[0].title == "First message");
}

version (unittest)
{
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.runtime.launch.types : ProcessLaunch;
}

version (unittest) private final class MetadataAgent : ClaudeCodeAgent, NativeSessionMetadataAgent
{
	int calls;
	Promise!(SessionMeta[string]) listing;

	this()
	{
		listing = new Promise!(SessionMeta[string]);
	}

	override string unavailableReason(const ref ResolvedSandbox sandbox)
	{
		return sandbox.env.get("TEST_UNAVAILABLE_REASON", null);
	}

	override SessionMeta readSessionMeta(const ref DiscoveredSession session)
	{
		return SessionMeta("First message", null, true);
	}

	Promise!(SessionMeta[string]) listNativeSessionMetadata(ProcessLaunch launch)
	{
		++calls;
		return listing;
	}
}

@("Discovery shares a profile metadata request and keeps the transcript title when the native title is empty")
unittest
{
	auto scratch = TestDir("ds");
	auto agent = new MetadataAgent;
	auto rule = agent.nativeHistoryRule;
	auto profile = NativeHistoryProfile(agent.driver, scratch.path, true);
	auto context = ConfiguredNativeHistoryContext("claude", "", "", false);
	auto service = new DiscoveryService(DiscoveryServiceHost(
		admitProjects: paths => resolve(),
		resolveCurrentNativeHistoryContext: (Agent actual, const ref ConfiguredNativeHistoryContext) {
			ResolvedSandbox sandbox;
			sandbox.env["HOME"] = scratch.path;
			sandbox.env[rule.profileEnvName] = profile.root;
			sandbox.isolate_filesystem = false;
			sandbox.isolate_environment = false;
			sandbox.isolate_processes = false;
			return ResolvedNativeHistoryContext(actual, sandbox, rule, profile);
		},
	));
	auto group = DiscoveryGroup(agent, profile, "claude", [context]);
	service.enrichSessionMetadata([group], DiscoveryScanOutput.init).ignoreResult();
	socketManager.loop();
	assert(agent.calls == 0);

	ScannedSessionRecord[] records;
	foreach (sid; ["first", "second"])
		records ~= ScannedSessionRecord(
			scanRecord: ImportableScanRecord(key: NativeSessionKey(agent.driver, profile.root, sid)),
			title: "Transcript " ~ sid);
	auto first = service.enrichSessionMetadata([group], DiscoveryScanOutput(records.dup));
	auto second = service.enrichSessionMetadata([group], DiscoveryScanOutput(records.dup));
	socketManager.loop();
	assert(agent.calls == 1);

	agent.listing.fulfill([
		"first": SessionMeta("", scratch.path),
		"second": SessionMeta("Native second", scratch.path),
	]);
	int checked;
	foreach (listing; [first, second])
		listing.then((DiscoveryScanOutput result) {
			assert(result.records.length == 2);
			assert(result.records[0].title == "Transcript first");
			assert(result.records[1].title == "Native second");
			assert(result.records[0].projectPath == scratch.path && result.records[1].projectPath == scratch.path);
			++checked;
		}).ignoreResult();
	socketManager.loop();
	assert(checked == 2);
}

@("Discovery reports an unavailable first listing context and clears the failure after recovery")
unittest
{
	import std.file : write;

	auto scratch = TestDir("ds");
	auto project = scratch.sub(buildPath("projects", "-some-project"));
	enum sessionId = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa";
	write(buildPath(project, sessionId ~ ".jsonl"), "{}\n");

	auto agent = new MetadataAgent;
	auto profile = NativeHistoryProfile(agent.driver, scratch.path, true);
	auto first = ConfiguredNativeHistoryContext("first", "", "", false);
	auto second = ConfiguredNativeHistoryContext("second", "", "", false);
	enum unavailableReason = "listing is unavailable for this context";
	bool firstUnavailable = true;
	ImportFailure[][] reports;
	auto service = new DiscoveryService(DiscoveryServiceHost(
		admitProjects: paths => resolve(),
		snapshotTasks: () => (DiscoveryTaskSnapshot[int]).init,
		snapshotNativeSessionOwners: (const ref NativeSessionCandidates) => NativeSessionOwners.init,
		snapshotNativeHistoryContexts: () => [second, first],
		tryConfiguredAgent: (string) => agent,
		resolveCurrentNativeHistoryContext: (Agent actual, const ref ConfiguredNativeHistoryContext context) {
			auto rule = actual.nativeHistoryRule;
			ResolvedSandbox sandbox;
			sandbox.env["HOME"] = scratch.path;
			sandbox.env[rule.profileEnvName] = profile.root;
			if (firstUnavailable && context.agentName == first.agentName)
				sandbox.env["TEST_UNAVAILABLE_REASON"] = unavailableReason;
			return ResolvedNativeHistoryContext(actual, sandbox, rule, profile);
		},
		loadSessionMetaCache: () => Persistence.CacheRow[].init,
		withMutationTransaction: (scope void delegate() work) => work(),
		reconcileImportableTasks: (ulong generation, ImportableTaskSpec[] desired) =>
			ImportableReconciliationCommit.init,
		broadcastWorkspaces: (WorkspaceInfo[]) {},
		broadcastScanStatus: (bool) {},
		reportImportFailures: (ImportFailure[] failures) { reports ~= failures; },
		upsertSessionMetaCache: (string driverName, string profileRoot, string id,
			long mtime, string projectPath, string title, bool hasMessages, string ownerSessionId) {},
	));

	service.enumerateSessions();
	socketManager.loop();
	assert(agent.calls == 0);
	assert(reports.length == 1 && reports[0] == [
		ImportFailure(agent.driver, profile.root, "Agent 'first': " ~ unavailableReason),
	]);

	firstUnavailable = false;
	agent.listing.fulfill([sessionId: SessionMeta("Native session", scratch.path)]);
	service.enumerateSessions();
	socketManager.loop();
	assert(agent.calls == 1);
	assert(reports.length == 2 && reports[1].length == 0);
}

@("Discovery offers sessions whose preview failed without caching the failure")
unittest
{
	import std.file : write;
	import cydo.agent.contract : SessionMeta;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.runtime.launch.types : ResolvedSandbox;

	static class FailingPreviewAgent : ClaudeCodeAgent
	{
		override SessionMeta readSessionMeta(const ref DiscoveredSession session)
		{
			throw new Exception("preview read failed");
		}
	}

	auto scratch = TestDir("ds");
	auto project = scratch.sub(buildPath("projects", "-some-project"));
	enum sessionId = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa";
	write(buildPath(project, sessionId ~ ".jsonl"), "{}\n");

	Agent agent = new FailingPreviewAgent();
	auto profile = NativeHistoryProfile(agent.driver, scratch.path);
	auto context = ConfiguredNativeHistoryContext("claude", "", "", false);
	ImportableTaskSpec[] imported;
	DiscoveryTaskSnapshot[int] tasks;
	int upsertCount;
	auto service = new DiscoveryService(DiscoveryServiceHost(
		admitProjects: paths => resolve(),
		snapshotTasks: () => tasks,
		snapshotNativeSessionOwners: (const ref NativeSessionCandidates) => NativeSessionOwners.init,
		snapshotNativeHistoryContexts: () => [context],
		tryConfiguredAgent: (string name) => name == "claude" ? agent : null,
		resolveCurrentNativeHistoryContext: (Agent actual,
			const ref ConfiguredNativeHistoryContext current) =>
			ResolvedNativeHistoryContext(actual, ResolvedSandbox.init,
				actual.nativeHistoryRule, profile),
		loadSessionMetaCache: () => Persistence.CacheRow[].init,
		withMutationTransaction: (scope void delegate() work) => work(),
		reconcileImportableTasks: (ulong generation, ImportableTaskSpec[] desired) {
			imported = desired;
			return ImportableReconciliationCommit.init;
		},
		broadcastWorkspaces: (WorkspaceInfo[] workspaces) {},
		broadcastScanStatus: (bool active) {},
		reportImportFailures: (ImportFailure[]) {},
		upsertSessionMetaCache: (string driverName, string profileRoot, string id,
			long mtime, string projectPath, string title, bool hasMessages, string ownerSessionId) { upsertCount++; },
	));

	service.enumerateSessions();
	socketManager.loop();

	assert(imported.length == 1);
	assert(imported[0].scanRecord.key.sessionId == sessionId);
	assert(imported[0].title == "(preview failed)");
	assert(upsertCount == 0);
}

unittest
{
	import ae.net.asockets : socketManager;
	import cydo.agent.drivers.claude : ClaudeCodeAgent;
	import cydo.runtime.launch.types : ResolvedSandbox;

	enum profileRoot = "/tmp/cydo-discovery-conflicted-cache-profile";
	int entryDeletes;
	Agent agent = new ClaudeCodeAgent();
	auto context = ConfiguredNativeHistoryContext("claude", "", "", false);
	auto service = new DiscoveryService(
		DiscoveryServiceHost(
			admitProjects: paths => resolve(),
			snapshotNativeSessionOwners: (const ref NativeSessionCandidates) => NativeSessionOwners.init,
			snapshotTasks: () {
				DiscoveryTaskSnapshot[int] snapshot;
				return snapshot;
			},
			snapshotNativeHistoryContexts: () => [context],
			tryConfiguredAgent: (string name) => name == "claude" ? agent : null,
			resolveCurrentNativeHistoryContext: (Agent actual,
				const ref ConfiguredNativeHistoryContext current) =>
				ResolvedNativeHistoryContext(actual, ResolvedSandbox.init,
					actual.nativeHistoryRule, NativeHistoryProfile(actual.driver, profileRoot)),
			loadSessionMetaCache: () => [Persistence.CacheRow("claude", profileRoot,
				"same-session", 1, "", "cached", true)],
			withMutationTransaction: (scope void delegate() work) => work(),
			reconcileImportableTasks: (ulong generation, ImportableTaskSpec[] desired) {
				assert(desired.length == 0);
				return ImportableReconciliationCommit.init;
			},
			broadcastWorkspaces: (WorkspaceInfo[] workspaces) {},
			broadcastScanStatus: (bool active) {},
			reportImportFailures: (ImportFailure[]) {},
			deleteSessionMetaCacheEntry: (string driverName, string root,
				string sessionId) { entryDeletes++; },
			deleteSessionMetaCacheGroup: (string driverName, string root) {
				assert(false, "a currently configured conflicted group must not be pruned");
			},
			upsertSessionMetaCache: (string driverName, string root, string sessionId,
				long mtime, string projectPath, string title, bool hasMessages, string ownerSessionId) {
				assert(false, "a conflicted group must not write cache metadata");
			},
		),
		(DiscoveryScanInput input) {
			DiscoveryScanOutput output;
			output.failedGroups[DiscoveryService.groupKey(agent.driver, profileRoot)] = "conflicted cache";
			return resolve(output);
		},
	);

	service.enumerateSessions();
	socketManager.loop();
	assert(entryDeletes == 0,
		"a failed profile group must preserve its root-qualified cache entries");
}

@("Discovery preserves the profile-qualified key of managed history")
unittest
{
	auto key = NativeSessionKey(AgentDriver.claude, "/tmp/cydo-discovery-inherited-profile", "managed-session");
	auto known = DiscoveryService.knownNativeSessionKeys([key: 1]);
	assert(known.length == 1 && DiscoveryService.sessionKey(key) in known);
}

@("An unscanned task project belongs to a workspace rooted at slash")
unittest
{
	import cydo.runtime.config : WorkspaceConfig;

	auto scratch = TestDir("ds");
	auto project = canonicalProjectPath(scratch.path);
	DiscoveryTaskSnapshot[int] tasks;
	tasks[1] = DiscoveryTaskSnapshot(1, 0, project);
	CydoConfig config;
	config.workspaces = [WorkspaceConfig(name: "root", root: "/")];
	auto service = new DiscoveryService(DiscoveryServiceHost.init);
	service.workspacesInfo = [WorkspaceInfo("root")];

	service.injectVirtualProjects(config.workspaces, tasks);
	assert(service.workspacesInfo.length == 1);
	assert(service.workspacesInfo[0].name == "root");
	auto projects = service.workspacesInfo[0].projects;
	assert(projects.length == 1 && projects[0].path == project && projects[0].virtual_);
}

unittest
{
	import ae.net.asockets : socketManager;
	import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
	import std.path : buildPath;
	import std.uuid : randomUUID;
	import cydo.agent.drivers.codex : CodexAgent;
	import cydo.agent.drivers.codex.history_fixtures : codexV1ChildHeader, codexV2ChildHeader;
	import cydo.runtime.launch.types : ResolvedSandbox;

	auto scratch = TestDir("a");
	auto profileRoot = scratch.path;
	auto sessions = buildPath(profileRoot, "sessions");
	mkdirRecurse(sessions);

	enum rootId = "01a226c8-d971-7153-a970-15754f74eb07";
	enum v1Id = "01a226c8-db15-79d1-8435-e3edb1a1e409";
	enum v2Id = "01a22d90-2ed2-7dc2-bc9b-79149dde99b8";
	enum v2Owner = "01a22d90-2e6d-7ea2-9ee1-b3c5847cf777";
	enum rootHeader = `{"type":"session_meta","payload":{"cwd":"/workspace","source":"vscode"}}`;
	enum prompt = `{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Check the rollout."}]}}`;

	void writeRollout(string id, string header)
	{
		write(buildPath(sessions, "rollout-2026-11-29T10-10-27-" ~ id ~ ".jsonl"),
			header ~ prompt ~ "\n");
	}

	writeRollout(rootId, rootHeader ~ "\n");
	writeRollout(v1Id, codexV1ChildHeader);
	writeRollout(v2Id, codexV2ChildHeader);

	auto persistence = Persistence(buildPath(profileRoot, "cache.sqlite"), Durability.fast);
	Agent agent = new CodexAgent();
	auto context = ConfiguredNativeHistoryContext("codex", "", "", false);
	ImportableTaskSpec[] desired;
	int reconciliations;
	int cacheWrites;
	auto service = new DiscoveryService(DiscoveryServiceHost(
		admitProjects: paths => resolve(),
		snapshotTasks: () => (DiscoveryTaskSnapshot[int]).init,
		snapshotNativeSessionOwners: (const ref NativeSessionCandidates) => NativeSessionOwners.init,
		snapshotNativeHistoryContexts: () => [context],
		tryConfiguredAgent: (string name) => name == "codex" ? agent : null,
		resolveCurrentNativeHistoryContext: (Agent actual,
			const ref ConfiguredNativeHistoryContext current) =>
			ResolvedNativeHistoryContext(actual, ResolvedSandbox.init,
				actual.nativeHistoryRule, NativeHistoryProfile(actual.driver, profileRoot)),
		loadSessionMetaCache: () => persistence.loadSessionMetaCache(),
		withMutationTransaction: (scope void delegate() work) => work(),
		reconcileImportableTasks: (ulong generation, ImportableTaskSpec[] specs) {
			desired = specs;
			reconciliations++;
			return ImportableReconciliationCommit.init;
		},
		broadcastWorkspaces: (WorkspaceInfo[] workspaces) {},
		broadcastScanStatus: (bool active) {},
		reportImportFailures: (ImportFailure[] failures) { assert(failures.length == 0); },
		deleteSessionMetaCacheEntry: (string driver, string root, string sessionId) {
			persistence.deleteSessionMetaCacheEntry(driver, root, sessionId);
		},
		deleteSessionMetaCacheGroup: (string driver, string root) {
			persistence.deleteSessionMetaCacheGroup(driver, root);
		},
		upsertSessionMetaCache: (string driver, string root, string sessionId,
			long mtime, string projectPath, string title, bool hasMessages, string ownerSessionId) {
			cacheWrites++;
			persistence.upsertSessionMetaCache(driver, root, sessionId, mtime, projectPath,
				title, hasMessages, ownerSessionId);
		},
	));

	service.enumerateSessions();
	socketManager.loop();
	assert(reconciliations == 1);
	assert(desired.length == 1 && desired[0].scanRecord.key.sessionId == rootId);
	assert(cacheWrites == 3);

	string[string] owners;
	foreach (row; persistence.loadSessionMetaCache())
	{
		assert(row.hasMessages, "Every rollout must have messages to exercise owner filtering");
		owners[row.sessionId] = row.ownerSessionId;
	}
	assert(owners == [rootId: "", v1Id: rootId, v2Id: v2Owner]);

	service.enumerateSessions();
	socketManager.loop();
	assert(reconciliations == 2);
	assert(desired.length == 1 && desired[0].scanRecord.key.sessionId == rootId);
	assert(cacheWrites == 3, "The second scan must reuse all three cached rows");
}

@("Discovery publishes projects and releases workspace lookups after admission")
unittest
{
	auto scratch = TestDir("discovery-admission");
	auto test = new WorkspaceDiscoveryTest;
	auto admission = new Promise!void;
	string[][] admitted;
	test.service.host_.admitProjects = (const(string)[] paths) {
		admitted ~= paths.dup;
		return admission;
	};
	auto project = ProjectInfo("repo", scratch.sub("repo"), false, true);
	auto config = testDiscoveryConfig([WorkspaceConfig(name: "ws", root: scratch.path)]);
	test.service.discoverWorkspaces(config);
	ProjectInfo[][] lookups;
	test.service.afterWorkspacesSettled!void(() {
		lookups ~= test.service.workspacesInfo[0].projects.dup;
		return resolve();
	}).ignoreResult();

	test.discoveries[0].fulfill([WorkspaceDiscoveryOutcome("ws", true, "", [project])]);
	socketManager.loop();
	assert(admitted == [[project.path]]);
	assert(test.service.workspacesInfo[0].discovery == WorkspaceDiscoveryState.pending);
	assert(test.broadcasts.length == 0 && lookups.length == 0);

	admission.fulfill();
	socketManager.loop();
	assert(test.service.workspacesInfo[0].discovery == WorkspaceDiscoveryState.ready);
	assert(test.broadcasts.length == 1 && test.broadcasts[0][0].projects == [project]);
	assert(lookups == [[project]]);
}

@("Import admission receives the final scanned and enriched project paths before reconciliation")
unittest
{
	import std.file : symlink, write;

	auto scratch = TestDir("import-admission");
	auto enriched = canonicalProjectPath(scratch.sub("enriched"));
	auto scanned = canonicalProjectPath(scratch.sub("scanned"));
	auto aliasPath = buildPath(scratch.path, "link");
	symlink(enriched, aliasPath);

	auto agent = new MetadataAgent;
	auto profile = NativeHistoryProfile(agent.driver, scratch.path, true);
	auto context = ConfiguredNativeHistoryContext("claude", "", "", false);
	auto scan = new Promise!DiscoveryScanOutput;
	auto admission = new Promise!void;
	string[][] admitted;
	ImportableTaskSpec[][] reconciled;
	auto service = new DiscoveryService(DiscoveryServiceHost(
		admitProjects: (const(string)[] paths) {
			admitted ~= paths.dup;
			return admission;
		},
		snapshotTasks: () => (DiscoveryTaskSnapshot[int]).init,
		snapshotNativeSessionOwners: (const ref NativeSessionCandidates) => NativeSessionOwners.init,
		snapshotNativeHistoryContexts: () => [context],
		tryConfiguredAgent: (string) => agent,
		resolveCurrentNativeHistoryContext: (Agent actual, const ref ConfiguredNativeHistoryContext) {
			auto rule = actual.nativeHistoryRule;
			ResolvedSandbox sandbox;
			sandbox.env["HOME"] = scratch.path;
			sandbox.env[rule.profileEnvName] = profile.root;
			return ResolvedNativeHistoryContext(actual, sandbox, rule, profile);
		},
		loadSessionMetaCache: () => Persistence.CacheRow[].init,
		withMutationTransaction: (scope void delegate() work) => work(),
		reconcileImportableTasks: (ulong, ImportableTaskSpec[] specs) {
			reconciled ~= specs;
			return ImportableReconciliationCommit.init;
		},
		broadcastWorkspaces: (WorkspaceInfo[]) {},
		broadcastScanStatus: (bool) {},
		reportImportFailures: (ImportFailure[] failures) { assert(failures.length == 0); },
		upsertSessionMetaCache: (string driver, string profile, string session, long mtime,
			string project, string title, bool hasMessages, string owner) {},
	), (DiscoveryScanInput) => scan);

	ScannedSessionRecord record(string id, string path)
	{
		auto history = buildPath(scratch.path, id ~ ".jsonl");
		write(history, "{}\n");
		return ScannedSessionRecord(ImportableScanRecord(
			NativeSessionKey(agent.driver, profile.root, id),
			DiscoveredSession(id, 1, history), "claude", [context], 1),
			1, id, path, false, true);
	}

	service.enumerateSessions();
	scan.fulfill(testScanOutput([record("enriched", ""), record("scanned", scanned)]));
	socketManager.loop();
	assert(agent.calls == 1 && admitted.length == 0 && reconciled.length == 0);

	agent.listing.fulfill(["enriched": SessionMeta("Native title", aliasPath)]);
	socketManager.loop();
	assert(admitted == [[enriched, scanned]]);
	assert(reconciled.length == 0 && service.scanInProgress);

	admission.fulfill();
	socketManager.loop();
	assert(reconciled.length == 1);
	assert(reconciled[0].map!(spec => spec.projectPath).array == admitted[0]);
	assert(!service.scanInProgress);
}
