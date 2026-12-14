module cydo.server.task_resources;

import std.algorithm.mutation : move;
import std.exception : enforce;

import cydo.agent.contract : ResourceDiscovery, ResourceRunState, TaskHistoryResolution,
	TaskHistoryResolutionKind, TaskResource;
import cydo.agent.session : NativeRunOutcome, NativeRunView;
import cydo.domain.storage.persistence : Persistence;
import cydo.domain.tasks.model : ProcessState, TaskData, TaskProcessQueue, ownerTid, resourceIdentity;
import cydo.protocol : TaskResourceKind, TaskStatus, TranslatedEvent;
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
	void delegate(scope const(int)[] tids) broadcastTaskUpdates;
	string delegate(string subject, string body) makeTaskDiagnosticEventJson;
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
			enforce(task.resource.kind != TaskResourceKind.claude_subagent || task.resourceToolUseId.length > 0,
				"Claude subagent requires its launch tool-use ID");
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
		return true;
	}

	ResourceDiscovery[TaskResource] discover(int owner, ResourceDiscovery[] discoveries,
		ResourceDiscoveryOrigin origin)
	{
		import std.algorithm : canFind;
		import std.traits : EnumMembers;

		auto indexed = owner in byOwner;
		ResourceDiscovery[TaskResource] candidates;
		foreach (discovery; discoveries)
			candidates[discovery.resource] = discovery;

		string checkIdentity(ResourceDiscovery discovery)
		{
			auto resource = discovery.resource;
			if (!resource.isVirtual || !resource.id.length || ![EnumMembers!TaskResourceKind].canFind(resource.kind)
				|| !discovery.title.length || (resource.kind == TaskResourceKind.claude_subagent && !discovery.toolUseId.length))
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

		bool scanned;
		string scanError;
		void scanSidecars()
		{
			scanned = true;
			try
			{
				auto resolution = host.resolveTaskHistory(owner);
				if (resolution.kind == TaskHistoryResolutionKind.access)
				{
					auto access = resolution.requireAccess();
					foreach (ancestor; access.agent.discoverResources(access, null))
						if (ancestor.resource !in candidates || !candidates[ancestor.resource].toolUseId.length)
							candidates[ancestor.resource] = ancestor;
				}
			}
			catch (Exception failure)
				scanError = failure.msg;
		}

		ResourceDiscovery[] batch;
		ResourceDiscovery[TaskResource] accepted;
		foreach (discovery; discoveries)
		{
			if (discovery.resource in accepted)
				continue;
			auto current = discovery;
			auto scanClaudeSidecars = origin == ResourceDiscoveryOrigin.live
				&& current.resource.kind == TaskResourceKind.claude_subagent;
			if (scanClaudeSidecars && !current.toolUseId.length)
			{
				if (!scanned)
					scanSidecars();
				auto identity = candidates[current.resource];
				if (!identity.toolUseId.length)
				{
					reportDiscoveryFailure(owner, discovery,
						scanError is null ? "Could not resolve launch metadata." : scanError, origin);
					continue;
				}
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
				chain ~= current;
				if (current.parentId is null)
					break;
				seen[current.resource] = true;
				auto parent = TaskResource(current.resource.kind, current.parentId);
				if ((indexed !is null && parent in *indexed) || parent in accepted)
					break;
				if (parent in seen)
				{
					error = "Cycle in resource discoveries.";
					break;
				}
				if (scanClaudeSidecars && parent !in candidates && !scanned)
					scanSidecars();
				auto ancestor = parent in candidates;
				if (ancestor is null)
				{
					error = scanClaudeSidecars && scanError !is null
						? scanError : "Could not resolve ancestor " ~ parent.id ~ ".";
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
		if (batch.length)
			allocate(owner, batch);
		return accepted;
	}

	private void reportDiscoveryFailure(int owner, ResourceDiscovery discovery, string detail,
		ResourceDiscoveryOrigin origin)
	{
		auto subject = TaskSessionRunner.resourceKindSubject(discovery.resource.kind);
		auto message = host.makeTaskDiagnosticEventJson(subject ~ " discovery failed",
			discovery.resource.id ~ ": " ~ detail);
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

	int[] allocate(int owner, ResourceDiscovery[] batch)
	{
		import std.datetime : Clock;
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
			enforce(discovery.resource.kind != TaskResourceKind.claude_subagent || discovery.toolUseId.length > 0,
				"Claude subagent requires its launch tool-use ID");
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
		if (!ordered.length)
			return null;

		struct AppliedResource
		{
			int tid;
			int parent;
			TaskStatus status;
			string relation;
			bool created;
			HistoryEventPipeline.ResourceRunUpdate run;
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
				if (resource.kind == TaskResourceKind.codex_thread)
					assert(discovery.runState == ResourceRunState.unknown);
				else
					run = host.historyPipeline().prepareResourceRun(
						existingTid is null ? null : &this.task(*existingTid), discovery);
				auto status = run.state == ResourceRunState.failed
					? TaskStatus.failed : TaskStatus.completed;
				if (existingTid !is null)
				{
					auto existingStatus = this.task(*existingTid).status;
					if (run.state != ResourceRunState.finished
						&& run.state != ResourceRunState.failed)
						status = existingStatus;
					if (existingStatus != status)
						host.persistence().setStatus(*existingTid, status);
					applied[resource] = AppliedResource(*existingTid, parent, status, run: run);
				}
				else
				{
					auto relation = resource.kind == TaskResourceKind.claude_pre_undo
						? "undo-backup" : "native-subagent";
					auto tid = host.persistence().allocateResourceTask(owner, parent, resource.kind, resource.id,
						relation, discovery.title, status, discovery.toolUseId);
					applied[resource] = AppliedResource(tid, parent, status, relation, true, run);
				}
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
				auto task = TaskData(tid, ownerTask.workspace, ownerTask.projectPath);
				task.agentName = ownerTask.agentName;
				task.parentTid = row.parent;
				task.resource = resource;
				task.resourceToolUseId = discovery.toolUseId;
				task.relationType = row.relation;
				task.title = discovery.title;
				task.titleGenDone = true;
				task.createdAt = task.lastActive = Clock.currStdTime;
				task.processQueue = new TaskProcessQueue(host.taskSessionRunner().makeProcessQueueSF(tid), ProcessState.Dead);
				host.configureHistoryDriver(task);
				host.putTask(tid, move(task));
				(*resources)[resource] = tid;
			}

			auto task = &this.task(tid);
			task.status = row.status;
			task.resourceDirectInput = discovery.directInput;
			task.resourceHistoryByteLimit = discovery.historyByteLimit;
			task.resourceMarkerAbsent = false;
			if (resource.kind != TaskResourceKind.codex_thread)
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
			host.historyPipeline().resolveResource(tid);
		host.broadcastTaskUpdates(updates);
		return tids;
	}

	int[] codexRunTids(int owner)
	{
		int[] tids;
		if (auto resources = owner in byOwner)
			foreach (resource, tid; *resources)
				if (resource.kind == TaskResourceKind.codex_thread)
					tids ~= tid;
		return tids;
	}

	void applyNativeRun(int tid, NativeRunView view)
	{
		auto task = &this.task(tid);
		assert(task.resource.kind == TaskResourceKind.codex_thread);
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
		}
		host.taskList.broadcastTaskUpdate(tid);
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
		auto message = host.makeTaskDiagnosticEventJson("Claude subagent mirror rows dropped",
			"Subagent " ~ resource.id ~ " sent transcript rows outside a live run.");
		reportDiagnostic(owner, resource, TranslatedEvent(message, rows[0]), HistoryEventRetention.task);
	}

	void deliverRuns(int owner)
	{
		if (auto resources = owner in byOwner)
			foreach (resource, tid; *resources)
				if (resource.kind != TaskResourceKind.codex_thread)
					host.historyPipeline().deliverResourceRun(tid);
	}

	void releaseRuns(int owner)
	{
		if (auto resources = owner in byOwner)
			foreach (resource, tid; *resources)
				if (resource.kind != TaskResourceKind.codex_thread)
					host.historyPipeline().releaseResourceRun(tid);
	}

	void refreshOwnerHistory(int owner)
	{
		if (auto resources = owner in byOwner)
		{
			auto tids = (*resources).values;
			foreach (tid; tids)
				host.historyPipeline().resolveResource(tid);
			host.broadcastTaskUpdates(tids);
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

	void invalidatePreUndoViews(int owner)
	{
		if (auto resources = owner in byOwner)
			foreach (resource, child; *resources)
				if (resource.kind == TaskResourceKind.claude_pre_undo)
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
