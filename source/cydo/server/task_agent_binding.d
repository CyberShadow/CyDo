module cydo.server.task_agent_binding;

import std.algorithm : filter;
import std.array : array;
import std.conv : to;
import std.datetime : Clock;
import std.typecons : Nullable;

import cydo.agent.resolver : isPoolName, resolveTaskAgentName, TaskAgentState, TaskAgentUnavailable;
import cydo.domain.agents.pool_selection : MemberFacts;
import cydo.domain.storage.persistence : Persistence;
import cydo.domain.task_types.catalog : TaskTypeCatalog;
import cydo.domain.task_types.definition : TaskTypeDef, byName, resolveModelClass;
import cydo.domain.tasks.model : TaskData, TaskTable;
import cydo.domain.usage.model_keys : appliesTo, usageModelKey;
import cydo.protocol : PoolStrategy;
import cydo.server.runtime_state : RuntimeState;
import cydo.workflow.sessions.task_runner : TaskSessionRunner;
import cydo.workflow.usage.service : PlanUsageService;

package(cydo.server) void bindTaskAgent(TaskData* td, ref TaskTable tasks,
	RuntimeState runtimeState, TaskTypeCatalog taskTypeCatalog, PlanUsageService planUsageService,
	ref Persistence persistence, scope bool delegate(int tid) hasSession,
	scope void delegate(ref TaskData) configureHistoryDriver,
	scope void delegate(int tid) touchAndPersistLastActive, scope void delegate(int tid) publishTask)
{
	if (!isPoolName(runtimeState.config, td.agentName))
		return;
	if (td.agentBound)
		resolveTaskAgentName(runtimeState.config, td.tid, td.agentName, true).require();
	if (hasSession(td.tid))
		throw new TaskAgentUnavailable(TaskAgentState.unallocatedPool,
			"Task names pool '" ~ td.agentName ~ "'. Wait for its previous session to close before trying again.");
	const nowUnix = Clock.currTime.toUnixTime;
	auto pool = runtimeState.config.agents.pools[td.agentName].pool;
	Nullable!long[string] lastUsedStdTime;
	if (pool.strategy != PoolStrategy.round_robin)
		foreach (ref task; tasks)
		{
			auto previous = &lastUsedStdTime.require(task.agentName);
			if (previous.isNull || previous.get < task.lastActive)
				*previous = task.lastActive;
		}
	auto member = runtimeState.poolAllocator.allocate(td.agentName, (string name) {
		MemberFacts facts;
		facts.member = name;
		facts.lastUsedStdTime = lastUsedStdTime.get(name, Nullable!long.init);
		if (pool.strategy == PoolStrategy.score)
		{
			auto agent = runtimeState.tryAgentByName(name);
			facts.driver = agent.driver.to!string;
			auto def = taskTypeCatalog.getTaskTypesForProject(td.projectPath).byName(td.taskType);
			auto definition = def is null ? TaskTypeDef.init : *def;
			facts.modelClass = td.overrides.model_class.isNull
				? resolveModelClass(definition.model_class, td.workspace, name)
				: td.overrides.model_class.get;
			facts.model = TaskSessionRunner.launchModelSpec(td.workspace, name, agent, def, td.overrides).model;
			auto modelKey = usageModelKey(agent.driver, facts.model);
			facts.rows = planUsageService.rowsFor(name, nowUnix)
				.filter!(usage => appliesTo(usage.row, modelKey)).array;
		}
		return facts;
	}, nowUnix);
	persistence.setAgentName(td.tid, member);
	td.agentName = member;
	configureHistoryDriver(*td);
	touchAndPersistLastActive(td.tid);
	publishTask(td.tid);
}
