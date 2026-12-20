module cydo.workflow.exporter.html;

import cydo.workflow.workspace.project_repos : ProjectRepoResolution;
version (unittest) import cydo.workflow.workspace.project_repos : ProjectRepoRegistry;

import std.conv : to;
import std.logger : infof;
import std.typecons : Nullable;

import ae.sys.data : Data;
import cydo.foundation.json : JSONFragment, jsonParse, toJson;

import cydo.agent.contract : Agent, DriverHistory, DriverHistoryLaunch, DriverHistoryLockPolicy,
	DriverServedHistoryAgent, SessionConfig;
import cydo.agent.resolver : checkedAgentExecutable, tryCreateConfiguredAgent, resolveTaskAgentName;
import cydo.runtime.config : AgentDriver, CydoConfig, agentLimitsConfigured;
import cydo.runtime.launch.types : RuntimeDirBase, AgentScopeHost, TaskIsolationOverrides;
import cydo.protocol : TaskEventEnvelope, TaskOverrides, TranslatedEvent, historyFrame, sequencedUserReceipt, TypeInfoEntry;
import cydo.protocol.references : ReferenceIndex;
import cydo.domain.storage.persistence : Persistence;
import cydo.domain.tasks.model : TaskData, TaskTable, parseRawTaskEnvelope, stdTimeToUnixMillis;
import cydo.foundation.text.jsonl : readCompleteJsonl;
import cydo.workflow.history.jsonl_store : loadTaskHistoryContent, toLoadedHistory;
import cydo.workflow.history.native_history : ConfiguredNativeHistoryContext, HistoryIndexTarget, ResolvedNativeHistoryContext, prepareHistoryIndexesNow, resolveNativeHistoryContext;
import cydo.agent.contract : HistoryAccess;

/// The events of a task whose agent serves its history itself. The export
/// has no sessions: the driver starts a process of its own for the read, and
/// the event loop runs until that read has settled and the process is gone.
private string[] driverServedEvents(DriverServedHistoryAgent driver,
	ref Persistence.TaskRow t, ResolvedNativeHistoryContext resolved)
{
	import ae.net.asockets : socketManager;
	import ae.utils.promise : resolve;
	import cydo.runtime.launch.sandbox : cleanup, prepareProcessLaunch;
	import cydo.runtime.launch.types : ProcessLaunch;

	ProcessLaunch launch;
	bool launched;
	DriverHistory history;
	Exception failure;
	driver.loadHistory(t.agentSessionId, resolved.profile, () => null, delegate const(bool[string])() => null, () {
		launch = prepareProcessLaunch(resolved.sandbox, resolved.rule, resolved.profile,
			"", checkedAgentExecutable(driver, resolved.sandbox));
		launched = true;
		SessionConfig config;
		config.workspace = t.workspace;
		return resolve(new DriverHistoryLaunch(t.tid, DriverHistoryLockPolicy.failIfBusy, launch, config));
	}).then((DriverHistory loaded) { history = loaded; },
		(Exception e) { failure = e; }).ignoreResult();
	socketManager.loop();
	if (launched)
		cleanup(launch.sandbox);
	if (failure !is null)
		throw new Exception("Cannot export task " ~ t.tid.to!string
			~ ": session history is unavailable: " ~ failure.msg);

	string[] events;
	auto references = ReferenceIndex(to!string(driver.driver));
	foreach (i, ref event; history.events)
	{
		auto payload = JSONFragment(event.translated);
		auto stored = toJson(TaskEventEnvelope(t.tid, event.ts.stdTime, payload));
		events ~= toJson(historyFrame(t.tid, i, event.ts.stdTime, payload, references.commit(i, stored).base));
	}
	return events;
}

/// Recursively collect all tasks reachable from rootTids via parent_tid.
/// Returns the deduplicated set (roots + all descendants).
Persistence.TaskRow[] collectTaskTree(Persistence.TaskRow[] allTasks, int[] rootTids)
{
	// Build tid → TaskRow index
	Persistence.TaskRow[int] byTid;
	foreach (ref t; allTasks)
		byTid[t.tid] = t;

	// Build parent → children map (using parent_tid column)
	int[][int] children;
	foreach (ref t; allTasks)
		if (t.parentTid != 0)
			children.require(t.parentTid) ~= t.tid;

	// BFS from rootTids collecting all descendants
	bool[int] visited;
	int[] queue;
	foreach (tid; rootTids)
		if (tid in byTid && tid !in visited)
		{
			visited[tid] = true;
			queue ~= tid;
		}

	Persistence.TaskRow[] result;
	while (queue.length > 0)
	{
		auto tid = queue[0];
		queue = queue[1 .. $];
		result ~= byTid[tid];
		if (auto ch = tid in children)
			foreach (childTid; *ch)
				if (childTid !in visited)
				{
					visited[childTid] = true;
					queue ~= childTid;
				}
	}
	return result;
}

/// Serialize task metadata and event history as the export JSON blob.
/// Format: {"tasks": [...], "events": {"<tid>": [TaskEventSeqEnvelope, ...]}, "typeInfo": [...]}
string exportTaskData(Persistence.TaskRow[] taskRows, ref CydoConfig config,
	TaskTable* allTasks, RuntimeDirBase runtimeBase,
	ProjectRepoResolution delegate(string) projectRepo, TypeInfoEntry[] typeInfo = null)
{
	import std.format : format;


	if (agentLimitsConfigured(config))
		infof("Agent limits are not applied to agents launched by `cydo %s`", "export-html");

	// Serialize task metadata
	static struct TaskExport
	{
		int tid;
		string title;
		string status;
		int parent_tid;
		string relation_type;
		string workspace;
		string project_path;
		string task_type;
		string entry_point;
		string agent_name;
		string driver;  // resolved runtime driver; empty for orphaned agents
		long created_at;
		long last_active;
	}

	// Cache agent instances by configured name
	Agent[string] agentCache;
	Agent getAgent(string agentName)
	{
		if (auto p = agentName in agentCache)
			return *p;
		auto a = tryCreateConfiguredAgent(config, agentName);
		if (a !is null)
		{
			agentCache[agentName] = a;
			return a;
		}
		return null;
	}

	TaskExport[] taskExports;
	foreach (ref t; taskRows)
	{
		auto task = allTasks is null ? null : t.tid in *allTasks;
		auto selected = resolveTaskAgentName(config, t.tid, t.agentName,
			task is null ? t.agentSessionId.length > 0 : task.agentBound);
		auto agent = selected.configured is null ? null : getAgent(selected.configured);
		taskExports ~= TaskExport(t.tid, t.title, t.status, t.parentTid,
			t.relationType, t.workspace, t.projectPath, t.taskType,
			t.entryPoint, t.agentName, agent is null ? "" : to!string(agent.driver),
			stdTimeToUnixMillis(t.createdAt), stdTimeToUnixMillis(t.lastActive));
	}

	// Load history events for each task
	string[][string] eventsMap;
	foreach (ref t; taskRows)
	{
		if (t.agentSessionId.length == 0)
			continue;

		auto agent = getAgent(t.agentName);
		if (agent is null)
			throw new Exception("Cannot export task " ~ t.tid.to!string
				~ ": configured agent '" ~ t.agentName ~ "' is unavailable");
		auto td = t.tid in *allTasks;
		if (td is null)
			throw new Exception("Cannot export task " ~ t.tid.to!string
				~ ": task context is unavailable");
		auto context = ConfiguredNativeHistoryContext(t.agentName, t.workspace,
			projectRepo(td.projectPath).repoPath, false, TaskIsolationOverrides(jsonParse!TaskOverrides(t.overrides)));
		auto resolved = resolveNativeHistoryContext(config, agent, context, Nullable!AgentScopeHost.init, runtimeBase);
		if (auto driver = HistoryAccess.driverServingHistory(agent))
		{
			eventsMap[format!"%d"(t.tid)] = driverServedEvents(driver, t, resolved);
			continue;
		}
		if (auto index = agent.historyLocatorIndex)
			prepareHistoryIndexesNow([HistoryIndexTarget(index, resolved.profile.driver, resolved.profile.root)]);
		auto jsonlPath = agent.historyPath(t.agentSessionId, resolved.profile);
		import std.file : exists, isFile;
		import std.path : isAbsolute;
		import std.stdio : File;
		if (jsonlPath.length == 0 || !isAbsolute(jsonlPath) || !exists(jsonlPath)
			|| !isFile(jsonlPath))
			throw new Exception("Cannot export task " ~ t.tid.to!string
				~ ": session history is unavailable");
		try
		{
			auto file = File(jsonlPath, "r");
		}
		catch (Exception)
			throw new Exception("Cannot export task " ~ t.tid.to!string
				~ ": session history is unreadable");

		import std.file : readText;
		auto content = agent.driver == AgentDriver.claude ? readCompleteJsonl(jsonlPath) : readText(jsonlPath);
		auto inactiveLines = agent.inactiveHistoryLines(content, jsonlPath);

		auto replay = agent.createHistoryReplay();
		auto loaded = toLoadedHistory(loadTaskHistoryContent(t.tid, content,
			delegate TranslatedEvent[](string line, int lineNum) {
				if (lineNum in inactiveLines)
					return [];
				return replay.translateHistoryLine(line, lineNum);
			}, replay.finishHistoryReplay));

		string[] evList;
		auto references = ReferenceIndex(to!string(agent.driver));
		foreach (i, ref msg; loaded.history)
			evList ~= exportHistoryEvent(msg, t.tid, i, references);
		eventsMap[format!"%d"(t.tid)] = evList;
	}

	// Build events JSON object manually
	import std.array : join;
	string eventsJson = "{";
	bool firstEntry = true;
	foreach (tidStr, evList; eventsMap)
	{
		if (!firstEntry)
			eventsJson ~= ",";
		firstEntry = false;
		eventsJson ~= toJson(tidStr) ~ ":[" ~ evList.join(",") ~ "]";
	}
	eventsJson ~= "}";

	return `{"tasks":` ~ toJson(taskExports) ~ `,"events":` ~ eventsJson
		~ `,"typeInfo":` ~ toJson(typeInfo) ~ `}`;
}

private string exportHistoryEvent(ref const Data msg, int tid, size_t seq, ref ReferenceIndex references)
{
	import ae.utils.array : as;

	string event;
	msg.enter((scope const(ubyte)[] bytes) {
		auto stored = bytes.as!(const(char)[]);
		auto view = parseRawTaskEnvelope(stored);
		auto base = references.commit(seq, stored).base;
		event = view.isUnconfirmed
			? sequencedUserReceipt(stored.idup, seq, base)
			: toJson(historyFrame(tid, seq, view.ts, JSONFragment(view.event), base));
	});
	return event;
}

unittest
{
	import cydo.foundation.testing : TestDir;
	import std.datetime : SysTime, UTC;
	import std.json : parseJSON;

	Persistence.TaskRow row;
	row.tid = 1;
	row.entryPoint = "agentic";
	row.createdAt = SysTime.fromUnixTime(1_700_000_000, UTC()).stdTime + 1_230_000;
	row.lastActive = SysTime.fromUnixTime(1_700_000_001, UTC()).stdTime + 4_560_000;

	auto runtime = TestDir("rt");
	auto runtimeBase = RuntimeDirBase(runtime.path, "cydo");
	CydoConfig config;
	auto task = parseJSON(exportTaskData([row], config, null, runtimeBase, path => ProjectRepoResolution(path, false)))["tasks"].array[0];
	assert(task["entry_point"].str == "agentic");
	assert(task["created_at"].integer == 1_700_000_000_123);
	assert(task["last_active"].integer == 1_700_000_001_456);

	row.lastActive = 0;
	task = parseJSON(exportTaskData([row], config, null, runtimeBase, path => ProjectRepoResolution(path, false)))["tasks"].array[0];
	assert(task["last_active"].integer == 0);
}

/// Read the export HTML template and inject jsonData by replacing
/// the __CYDO_EXPORT_DATA__ placeholder. Escapes </script> sequences
/// in the data to prevent breaking the script block.
string buildExportHtml(string templatePath, string jsonData)
{
	import std.file : readText;
	import std.string : replace;

	auto html = readText(templatePath);
	auto escaped = jsonData.replace("</script>", `<\/script>`);
	return html.replace("__CYDO_EXPORT_DATA__", escaped);
}

unittest // Export locates history in the profile inherited by a task's environment.
{
	import configy.attributes : SetInfo;
	import cydo.runtime.config : AgentConfig;
	import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
	import std.json : parseJSON;
	import std.path : buildPath;
	import cydo.foundation.testing : ScopedEnv, TestDir;

	auto scratch = TestDir("ex");
	auto root = scratch.path;
	auto profile = buildPath(root, "inherited");
	auto projects = buildPath(profile, "projects", "project");
	mkdirRecurse(projects);

	auto profileEnv = ScopedEnv([
		"CLAUDE_CONFIG_DIR": profile, "HOME": null,
		"XDG_CONFIG_HOME": null, "GIT_CONFIG_GLOBAL": null,
	]);

	CydoConfig config;
	config.agents["claude"] = AgentConfig(driver: SetInfo!AgentDriver(AgentDriver.claude));
	config.sandbox.env["HOME"] = root;
	config.sandbox.isolate_environment = SetInfo!bool(true);
	enum sessionId = "export-overridden-profile";
	write(buildPath(projects, sessionId ~ ".jsonl"),
		`{"type":"user","uuid":"message","message":{"role":"user","content":"from inherited profile"}}` ~ "\n");

	auto projectRepos = new ProjectRepoRegistry();
	projectRepos.admitBeforeLoop([root]);
	foreach (projectPath; [root, ""])
	{
		TaskTable tasks;
		tasks[1] = TaskData(1, "", projectPath);
		auto row = Persistence.TaskRow(tid: 1, projectPath: projectPath, agentName: "claude",
			agentSessionId: sessionId, overrides: `{"isolate_environment":false}`);
		auto selected = collectTaskTree([row], [1]);
		auto events = parseJSON(exportTaskData(selected, config, &tasks, RuntimeDirBase(root, "cydo"),
			path => projectRepos.lookup(path)))["events"]["1"].array;
		assert(events.length == 1);
	}
}

@("Export rejects an envelope without either event key")
unittest
{
	import ae.sys.data : Data;
	import core.exception : AssertError;
	import std.exception : assertThrown;

	auto row = Data(`{"tid":1,"ts":0}`);
	ReferenceIndex references;
	assertThrown!AssertError(exportHistoryEvent(row, 1, 0, references));
}

@("Export keeps unconfirmed user rows at their stored sequence")
unittest
{
	import ae.sys.data : Data;

	auto row = Data(`{"tid":1,"unconfirmedUserEvent":{"type":"item/started","item_type":"user_message","pending":true}}`);
	ReferenceIndex references;
	assert(exportHistoryEvent(row, 1, 3, references) ==
		`{"tid":1,"unconfirmedUserEvent":{"type":"item/started","item_type":"user_message","pending":true},"seq":3}`);
}

@("JSONL export references match HistoryStore for the same entries")
unittest
{
	import cydo.domain.tasks.model : HistoryStore, Watermark;
	import cydo.protocol : Base, TaskEventSeqEnvelope;

	auto receipt = Data(`{"tid":1,"unconfirmedUserEvent":{},"browser_nonce":"client"}`);
	auto echo = Data(`{"tid":1,"ts":0,"event":{"type":"item/started","item_type":"user_message","uuid":"echo","browser_nonce":"client"}}`);
	HistoryStore history;
	history.reset(Watermark.none());
	history.appendLive(receipt, null);
	history.appendLive(echo, null);

	ReferenceIndex references;
	assert(exportHistoryEvent(receipt, 1, 0, references) == sequencedUserReceipt(
		`{"tid":1,"unconfirmedUserEvent":{},"browser_nonce":"client"}`, 0, history.baseAt(0)));
	auto frame = jsonParse!TaskEventSeqEnvelope(exportHistoryEvent(echo, 1, 1, references));
	assert(frame.base.json == Base.wire(history.baseAt(1).primary).json);
	assert(frame.base.json == "0");
}
