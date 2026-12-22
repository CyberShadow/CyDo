module cydo.server.task_resources;

import cydo.foundation.json : isOwnedJson;
import std.algorithm.mutation : move;
import std.exception : enforce;

import cydo.agent.contract : ResourceDiscovery, ResourceRunState, TaskHistoryResolution,
	TaskHistoryResolutionKind, TaskResource;
import cydo.agent.drivers.claude : ClaudeCodeAgent;
import cydo.agent.session : NativeRunOutcome, NativeRunView;
import cydo.domain.storage.persistence : Persistence;
import cydo.domain.tasks.model : ProcessState, TaskData, TaskProcessQueue, ownerTid, runStateFromOwnerHost, resourceIdentity;
import cydo.foundation.json : toJson;
import cydo.protocol : TaskDiagnosticEvent, TaskDiagnosticSeverity, TaskResourceKind, TaskStatus,
	TranslatedEvent;
import cydo.runtime.config : AgentDriver;
import cydo.server.task_list : TaskList;
import cydo.workflow.history.pipeline : HistoryEventPipeline, HistoryEventRetention;
import cydo.workflow.sessions.task_runner : TaskSessionRunner;

package(cydo):

enum ResourceDiscoveryOrigin { historyReplay, live }

struct TaskResourcesHost
{
	TaskList taskList;
	Persistence* delegate() persistence;
	HistoryEventPipeline delegate() historyPipeline;
	TaskSessionRunner delegate() taskSessionRunner;
	TaskData* delegate(int tid) getTask;
	void delegate(scope void delegate(ref TaskData td)) forEachTask;
	void delegate(int tid, TaskData td) putTask;
	void delegate(ref TaskData td) configureHistoryDriver;
	TaskHistoryResolution delegate(int tid) resolveTaskHistory;
	void delegate(scope void delegate() work) withMutationTransaction;
	void delegate(scope const(int)[] tids) markResourceCatalogChanges;
}

private bool requiresLaunchToolUse(TaskResourceKind kind) pure
{
	return kind == TaskResourceKind.claude_subagent || kind == TaskResourceKind.agy_subagent;
}

final class TaskResources
{
	private TaskResourcesHost host;
	private int[TaskResource][int] byOwner;

	this(TaskResourcesHost host)
	{
		this.host = host;
	}

	void initializeLoaded()
	{
		indexLoaded();
		foreach (resources; byOwner)
			foreach (tid; resources)
				if (!this.task(tid).needsRewindDiscovery())
					host.historyPipeline().resolveResource(tid);
	}

	void indexLoaded()
	{
		host.forEachTask((ref TaskData task) {
			if (!task.resource.isVirtual)
				return;
			enforce(task.agentSessionId.length == 0 && task.worktreeTid == 0,
				"Virtual task must not own a session or use a worktree");
			enforce(task.status == TaskStatus.completed || task.status == TaskStatus.failed,
				"Virtual task requires a terminal persisted status");
			enforce(task.resource.id.length != 0, "Virtual task requires a native resource id");
			enforce(!requiresLaunchToolUse(task.resource.kind) || task.resourceToolUseId.length > 0,
				TaskSessionRunner.resourceKindSubject(task.resource.kind) ~ " requires its launch tool-use ID");
			auto owner = ownerTid(task, host.getTask);
			auto resources = &byOwner.require(owner);
			enforce(task.resource !in *resources, "Duplicate virtual task resource");
			(*resources)[task.resource] = task.tid;
			task.agentName = this.task(owner).agentName;
			host.configureHistoryDriver(task);
		});
	}

	void discoverFromHistory(int owner, ResourceDiscovery[] discoveries)
	{
		auto accepted = discover(owner, discoveries, ResourceDiscoveryOrigin.historyReplay);
		auto resources = owner in byOwner;
		if (resources is null)
			return;
		auto agent = host.taskSessionRunner().taskAgent(owner);
		if (agent is null || agent.driver != AgentDriver.claude)
			return;
		foreach (resource, tid; *resources)
			if (resource.kind == TaskResourceKind.claude_pre_undo && resource !in accepted)
			{
				this.task(tid).resourceHistoryByteLimit.nullify();
				this.task(tid).resourceMarkerAbsent = true;
				host.historyPipeline().resolveResource(tid);
			}
	}

	bool discoverLive(int owner, ref ResourceDiscovery discovery)
	{
		auto accepted = discover(owner, [discovery], ResourceDiscoveryOrigin.live);
		auto resolved = discovery.resource in accepted;
		if (resolved is null)
			return false;
		discovery = *resolved;
		discovery.createdAt = 0;
		discovery.lastActive = 0;
		return true;
	}

	ResourceDiscovery[TaskResource] discover(int owner, ResourceDiscovery[] discoveries,
		ResourceDiscoveryOrigin origin)
	{
		import std.algorithm : canFind;
		import std.datetime : Clock;
		import std.traits : EnumMembers;

		auto indexed = owner in byOwner;
		ResourceDiscovery[TaskResource] candidates;
		bool[TaskResource] liveBatch;
		foreach (discovery; discoveries)
		{
			if (origin == ResourceDiscoveryOrigin.live)
			{
				assert(discovery.createdAt == 0 && discovery.lastActive == 0,
					"Live resource discoveries carry no historical timestamps");
				liveBatch[discovery.resource] = true;
			}
			candidates[discovery.resource] = discovery;
		}
		const liveNow = origin == ResourceDiscoveryOrigin.live ? Clock.currStdTime : 0;

		string checkIdentity(ResourceDiscovery discovery)
		{
			auto resource = discovery.resource;
			if (!resource.isVirtual || !resource.id.length || ![EnumMembers!TaskResourceKind].canFind(resource.kind)
				|| !discovery.title.length || (requiresLaunchToolUse(resource.kind) && !discovery.toolUseId.length))
				return "Invalid launch identity.";
			if (indexed !is null)
				if (auto tid = resource in *indexed)
				{
					auto task = &this.task(*tid);
					auto identity = resourceIdentity(*task, owner, host.getTask);
					if (discovery.parentId != identity.parentId || discovery.toolUseId != identity.toolUseId)
						return "Launch identity changed.";
				}
			return null;
		}

		import std.typecons : Nullable;

		struct SidecarLookup
		{
			Nullable!ResourceDiscovery discovery;
			string error;
		}

		static assert(isOwnedJson!SidecarLookup);

		SidecarLookup[TaskResource] sidecars;
		ResourceDiscovery[] sidecarDiscoveries;
		Nullable!string ownerPath;
		SidecarLookup lookupSidecar(TaskResource resource)
		{
			if (auto cached = resource in sidecars)
				return *cached;
			SidecarLookup result;
			try
			{
				if (ownerPath.isNull)
				{
					auto resolution = host.resolveTaskHistory(owner);
					ownerPath = resolution.kind == TaskHistoryResolutionKind.access
						? resolution.requireAccess().path : null;
				}
				if (ownerPath.get.length)
				{
					result.discovery = ClaudeCodeAgent.subagentSidecar(ownerPath.get, resource.id);
					if (!result.discovery.isNull)
						sidecarDiscoveries ~= result.discovery.get;
				}
			}
			catch (Exception failure)
				result.error = failure.msg;
			sidecars[resource] = result;
			return result;
		}

		ResourceDiscovery[] batch;
		ResourceDiscovery[TaskResource] accepted;
		foreach (discovery; discoveries)
		{
			if (discovery.resource in accepted)
				continue;
			auto current = discovery;
			auto lookupClaudeSidecars = origin == ResourceDiscoveryOrigin.live
				&& current.resource.kind == TaskResourceKind.claude_subagent;
			if (lookupClaudeSidecars && !current.toolUseId.length)
			{
				auto sidecar = lookupSidecar(current.resource);
				if (sidecar.discovery.isNull || !sidecar.discovery.get.toolUseId.length)
				{
					reportDiscoveryFailure(owner, discovery,
						sidecar.error is null ? "Could not resolve launch metadata." : sidecar.error, origin);
					continue;
				}
				auto identity = sidecar.discovery.get;
				current.title = identity.title;
				current.parentId = identity.parentId;
				current.toolUseId = identity.toolUseId;
				candidates[current.resource] = current;
			}
			ResourceDiscovery[] chain;
			bool[TaskResource] seen;
			string error;
			while (true)
			{
				if ((error = checkIdentity(current)) !is null)
					break;
				if (current.resource in liveBatch)
				{
					if (indexed is null || current.resource !in *indexed)
						current.createdAt = current.lastActive = liveNow;
					else
						current.createdAt = current.lastActive = 0;
				}
				chain ~= current;
				if (current.parentId is null)
					break;
				seen[current.resource] = true;
				auto parent = TaskResource(current.resource.kind, current.parentId);
				if (indexed !is null)
					if (auto parentTid = parent in *indexed)
					{
						if (lookupClaudeSidecars)
							for (auto ancestorTid = *parentTid; ancestorTid != owner;)
							{
								auto ancestor = &this.task(ancestorTid);
								if (ancestor.createdAt == 0 || ancestor.lastActive == 0)
									lookupSidecar(ancestor.resource);
								ancestorTid = ancestor.parentTid;
							}
						break;
					}
				if (parent in accepted)
					break;
				if (parent in seen)
				{
					error = "Cycle in resource discoveries.";
					break;
				}
				string lookupError;
				if (lookupClaudeSidecars && parent !in candidates)
				{
					auto sidecar = lookupSidecar(parent);
					if (!sidecar.discovery.isNull)
						candidates[parent] = sidecar.discovery.get;
					lookupError = sidecar.error;
				}
				auto ancestor = parent in candidates;
				if (ancestor is null)
				{
					error = lookupError is null ? "Could not resolve ancestor " ~ parent.id ~ "." : lookupError;
					break;
				}
				current = *ancestor;
			}
			if (error !is null)
			{
				reportDiscoveryFailure(owner, discovery, error, origin);
				continue;
			}
			foreach (entry; chain)
			{
				accepted[entry.resource] = entry;
				batch ~= entry;
			}
		}
		TimestampRefill[] timestampRefills;
		if (indexed !is null)
		{
			foreach (sidecar; sidecarDiscoveries)
			{
				auto existingTid = sidecar.resource in *indexed;
				if (existingTid is null)
					continue;
				auto existing = &this.task(*existingTid);
				const needsRefill = (existing.createdAt == 0 && sidecar.createdAt != 0)
					|| (existing.lastActive == 0 && sidecar.lastActive != 0);
				if (!needsRefill || checkIdentity(sidecar) !is null)
					continue;
				if (sidecar.resource in accepted)
				{
					foreach (ref entry; batch)
						if (entry.resource == sidecar.resource)
						{
							entry.createdAt = sidecar.createdAt;
							entry.lastActive = sidecar.lastActive;
							break;
						}
				}
				else
					timestampRefills ~= TimestampRefill(*existingTid, sidecar.createdAt, sidecar.lastActive);
			}
		}
		if (batch.length || timestampRefills.length)
			allocate(owner, batch, timestampRefills);
		return accepted;
	}

	private void reportDiscoveryFailure(int owner, ResourceDiscovery discovery, string detail,
		ResourceDiscoveryOrigin origin)
	{
		auto subject = TaskSessionRunner.resourceKindSubject(discovery.resource.kind);
		auto message = toJson(TaskDiagnosticEvent(severity: TaskDiagnosticSeverity.error,
			subject: subject ~ " discovery failed", body: discovery.resource.id ~ ": " ~ detail));
		auto retention = origin == ResourceDiscoveryOrigin.live
			? HistoryEventRetention.task : HistoryEventRetention.generation;
		reportDiagnostic(owner, discovery.resource, TranslatedEvent(message, discovery.discoverySource), retention);
	}

	private void reportDiagnostic(int owner, TaskResource resource, TranslatedEvent event,
		HistoryEventRetention retention)
	{
		auto resources = owner in byOwner;
		auto tid = resources is null ? null : resource in *resources;
		if (tid is null)
		{
			if (host.taskSessionRunner().noteUnmappedResourceViolation(owner, resource))
				host.historyPipeline().appendAndBroadcastTaskEvent(owner, event, retention: retention);
		}
		else if (auto scopeToken = host.taskSessionRunner().resourceDiagnosticScope(owner, resource))
			host.historyPipeline().retainResourceDiagnostic(*tid, scopeToken, event);
	}

	private struct TimestampRefill
	{
		int tid;
		long createdAt;
		long lastActive;
	}

	int[] allocate(int owner, ResourceDiscovery[] batch, TimestampRefill[] timestampRefills = null)
	{
		import std.traits : EnumMembers;
		import std.algorithm : canFind;

		auto ownerTask = enforce(host.getTask(owner), "Resource owner does not exist");
		enforce(!ownerTask.resource.isVirtual && ownerTask.status != TaskStatus.importable,
			"Resource owner must be a durable whole-session task");
		enforce(host.taskSessionRunner().nativeSessionIdForOwnership(*ownerTask).length > 0,
			"Resource owner must have a native session ID");
		ResourceDiscovery[TaskResource] discoveries;
		foreach (ref discovery; batch)
		{
			enforce(discovery.resource.isVirtual && discovery.resource.id.length != 0
				&& [EnumMembers!TaskResourceKind].canFind(discovery.resource.kind),
				"Discovery requires a kind and durable native id");
			enforce(discovery.title.length > 0, "Resource discovery requires a title");
			enforce(!requiresLaunchToolUse(discovery.resource.kind) || discovery.toolUseId.length > 0,
				TaskSessionRunner.resourceKindSubject(discovery.resource.kind) ~ " requires its launch tool-use ID");
			enforce(discovery.resource !in discoveries, "Duplicate resource discovery in batch");
			discoveries[discovery.resource] = discovery;
		}

		auto indexedResources = owner in byOwner;
		int* indexed(TaskResource resource)
		{
			return indexedResources is null ? null : resource in *indexedResources;
		}

		bool[TaskResource] visiting;
		bool[TaskResource] validated;
		TaskResource[] ordered;
		void validate(TaskResource resource)
		{
			if (resource in validated)
				return;
			enforce(resource !in visiting, "Cycle in resource discoveries");
			visiting[resource] = true;
			auto discovery = discoveries[resource];
			int parent = owner;
			if (discovery.parentId !is null)
			{
				auto parentResource = TaskResource(resource.kind, discovery.parentId);
				if (auto parentTid = indexed(parentResource))
					parent = *parentTid;
				else
				{
					enforce(parentResource in discoveries, "Missing parent resource discovery");
					validate(parentResource);
					parent = 0;
				}
			}
			if (auto resourceTid = indexed(resource))
			{
				auto existing = &this.task(*resourceTid);
				enforce(parent != 0 && existing.parentTid == parent, "Virtual task parent changed");
				enforce(existing.resourceToolUseId == discovery.toolUseId, "Virtual task launch tool-use ID changed");
			}
			visiting.remove(resource);
			validated[resource] = true;
			ordered ~= resource;
		}
		foreach (ref discovery; batch)
			validate(discovery.resource);
		if (!ordered.length && !timestampRefills.length)
			return null;

		struct AppliedResource
		{
			int tid;
			int parent;
			TaskStatus status;
			string relation;
			bool created;
			HistoryEventPipeline.ResourceRunUpdate run;
			long createdAt;
			long lastActive;
		}

		AppliedResource[TaskResource] applied;
		host.withMutationTransaction({
			foreach (resource; ordered)
			{
				auto discovery = discoveries[resource];
				int parent = owner;
				if (discovery.parentId !is null)
				{
					auto parentResource = TaskResource(resource.kind, discovery.parentId);
					if (auto parentTid = indexed(parentResource))
						parent = *parentTid;
					else
						parent = applied[parentResource].tid;
				}
				auto existingTid = indexed(resource);
				HistoryEventPipeline.ResourceRunUpdate run;
				if (runStateFromOwnerHost(resource.kind))
					assert(discovery.runState == ResourceRunState.unknown);
				else
					run = host.historyPipeline().prepareResourceRun(
						existingTid is null ? null : &this.task(*existingTid), discovery);
				auto status = run.state == ResourceRunState.failed
					? TaskStatus.failed : TaskStatus.completed;
				if (existingTid !is null)
				{
					auto existing = &this.task(*existingTid);
					auto existingStatus = existing.status;
					if (run.state != ResourceRunState.finished
						&& run.state != ResourceRunState.failed)
						status = existingStatus;
					if (existingStatus != status)
						host.persistence().setStatus(*existingTid, status);
					auto createdAt = existing.createdAt != 0 ? existing.createdAt : discovery.createdAt;
					auto lastActive = existing.lastActive != 0 ? existing.lastActive : discovery.lastActive;
					if (createdAt != existing.createdAt)
						host.persistence().setCreatedAt(*existingTid, createdAt);
					if (lastActive != existing.lastActive)
						host.persistence().setLastActive(*existingTid, lastActive);
					applied[resource] = AppliedResource(*existingTid, parent, status, run: run,
						createdAt: createdAt, lastActive: lastActive);
				}
				else
				{
					auto relation = resource.kind == TaskResourceKind.claude_pre_undo
						? "undo-backup" : "native-subagent";
					auto tid = host.persistence().allocateResourceTask(owner, parent, resource.kind, resource.id,
						relation, discovery.title, status, discovery.createdAt, discovery.lastActive,
						discovery.toolUseId);
					applied[resource] = AppliedResource(tid, parent, status, relation, true, run,
						discovery.createdAt, discovery.lastActive);
				}
			}
			foreach (ref refill; timestampRefills)
			{
				auto existing = &this.task(refill.tid);
				refill.createdAt = existing.createdAt != 0 ? existing.createdAt : refill.createdAt;
				refill.lastActive = existing.lastActive != 0 ? existing.lastActive : refill.lastActive;
				if (refill.createdAt != existing.createdAt)
					host.persistence().setCreatedAt(refill.tid, refill.createdAt);
				if (refill.lastActive != existing.lastActive)
					host.persistence().setLastActive(refill.tid, refill.lastActive);
			}
		});

		auto resources = &byOwner.require(owner);
		int[] updates;
		foreach (resource; ordered)
		{
			auto discovery = discoveries[resource];
			auto row = applied[resource];
			auto tid = row.tid;
			if (row.created)
			{
				auto task = TaskData(tid, ownerTask.workspace, ownerTask.projectPath, true);
				task.agentName = ownerTask.agentName;
				task.parentTid = row.parent;
				task.resource = resource;
				task.resourceToolUseId = discovery.toolUseId;
				task.relationType = row.relation;
				task.title = discovery.title;
				task.titleGenDone = true;
				task.installProcessQueue(new TaskProcessQueue(host.taskSessionRunner().makeProcessQueueSF(tid), ProcessState.Dead));
				host.configureHistoryDriver(task);
				host.putTask(tid, move(task));
				(*resources)[resource] = tid;
			}

			auto task = &this.task(tid);
			task.status = row.status;
			task.createdAt = row.createdAt;
			task.lastActive = row.lastActive;
			task.resourceDirectInput = discovery.directInput;
			task.resourceHistoryByteLimit = discovery.historyByteLimit;
			task.resourceMarkerAbsent = false;
			if (!runStateFromOwnerHost(resource.kind))
				host.historyPipeline().applyResourceRun(tid, row.run);
			else if (row.created)
				host.taskSessionRunner().associateResource(owner, tid);

			updates ~= tid;
		}

		int[] tids;
		foreach (ref discovery; batch)
			tids ~= (*resources)[discovery.resource];
		foreach (tid; updates)
			if (host.taskSessionRunner().attachResourceRoute(owner, tid))
				host.historyPipeline().resourceRouteAttached(tid);
		foreach (tid; updates)
		{
			host.historyPipeline().resolveResource(tid);
			auto task = &this.task(tid);
			if (task.catalogPending)
				task.catalogPending = false;
		}
		foreach (refill; timestampRefills)
		{
			auto task = &this.task(refill.tid);
			task.createdAt = refill.createdAt;
			task.lastActive = refill.lastActive;
			updates ~= refill.tid;
		}
		host.markResourceCatalogChanges(updates);
		return tids;
	}

	void applyNativeRun(int tid, NativeRunView view)
	{
		auto task = &this.task(tid);
		assert(runStateFromOwnerHost(task.resource.kind));
		if (task.resourceNativeRun == view)
			return;
		task.resourceNativeRun = view;
		if (!view.running && view.outcome != NativeRunOutcome.none)
		{
			auto status = view.outcome == NativeRunOutcome.failed ? TaskStatus.failed : TaskStatus.completed;
			if (task.status != status)
			{
				host.persistence().setStatus(tid, status);
				task.status = status;
			}
			if (!view.hostGone && host.taskSessionRunner().resourceSessionForTask(*task) is null)
				host.historyPipeline().resourceHistoryStale(tid);
		}
		host.taskList.catalogChanged(tid);
	}

	void routeMirrorRows(int owner, TaskResource resource, string[] rows)
	{
		if (!rows.length)
			return;
		auto resources = owner in byOwner;
		auto tid = resources is null ? null : resource in *resources;
		if (tid !is null)
		{
			assert(this.task(*tid).resource == resource);
			if (host.historyPipeline().appendResourceRows(*tid, rows))
				return;
		}
		auto message = toJson(TaskDiagnosticEvent(severity: TaskDiagnosticSeverity.error,
			subject: "Claude subagent mirror rows dropped",
			body: "Subagent " ~ resource.id ~ " sent transcript rows outside a live run."));
		reportDiagnostic(owner, resource, TranslatedEvent(message, rows[0]), HistoryEventRetention.task);
	}

	void deliverRuns(int owner)
	{
		if (auto resources = owner in byOwner)
			foreach (resource, tid; *resources)
				if (!runStateFromOwnerHost(resource.kind))
					host.historyPipeline().deliverResourceRun(tid);
	}

	void releaseRuns(int owner)
	{
		if (auto resources = owner in byOwner)
			foreach (resource, tid; *resources)
				if (!runStateFromOwnerHost(resource.kind))
					host.historyPipeline().releaseResourceRun(tid);
	}

	void refreshOwnerHistory(int owner)
	{
		if (auto resources = owner in byOwner)
		{
			auto tids = (*resources).values;
			foreach (tid; tids)
				host.historyPipeline().resolveResource(tid);
			host.markResourceCatalogChanges(tids);
		}
	}

	int[] tids(int owner)
	{
		auto resources = owner in byOwner;
		return resources is null ? null : (*resources).values;
	}

	int[] inheritOwnerAgent(int owner)
	{
		int[] updates;
		if (auto resources = owner in byOwner)
		{
			auto agentName = task(owner).agentName;
			foreach (child; *resources)
			{
				task(child).agentName = agentName;
				host.historyPipeline().resolveResource(child);
				updates ~= child;
			}
		}
		return updates;
	}

	void invalidateOwnerHistoryViews(int owner, bool ownerTruncated)
	{
		if (auto resources = owner in byOwner)
			foreach (resource, child; *resources)
				if (resource.kind == TaskResourceKind.claude_pre_undo
					|| (ownerTruncated && (resource.kind == TaskResourceKind.copilot_subagent
						|| resource.kind == TaskResourceKind.agy_subagent)))
					host.historyPipeline().resolveResource(child, invalidate: true);
	}

	private ref TaskData task(int tid)
	{
		auto row = host.getTask(tid);
		assert(row !is null);
		return *row;
	}

	version (unittest) ref int[TaskResource][int] testIndex() return { return byOwner; }
}
