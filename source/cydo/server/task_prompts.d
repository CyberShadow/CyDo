module cydo.server.task_prompts;

import cydo.workflow.workspace.project_repos : ProjectRepoResolution;

import cydo.domain.tasks.model : TaskTable;
import std.conv : to;
import std.exception : enforce;
import std.file : FileException;
import std.string : representation, strip;
import std.typecons : Nullable;

import cydo.foundation.client : Client;
import ae.sys.data : Data;
import cydo.foundation.json : jsonParse, toJson;

import cydo.agent.contract : Agent;
import cydo.agent.resolver : PrivilegedTaskOverrideRefusal, TaskAgent, TaskAgentUnavailable;
import cydo.agent.session : SubmissionOutcome;
import cydo.domain.task_types.definition : SingletonDef, TaskTemplateSource, TaskTypeDef, UserEntryPointDef,
	applyTaskOverrides, byName, copyTaskTypeDefinition, hasTaskSystemPrompt, loadProjectMemory, loadTaskTypeSystemPrompt, promptTemplateSource,
	readProjectMemory, renderPromptSource, resolvePromptSource, singletonsOfferedTo, substituteVars;
import cydo.domain.tasks.audience : TaskAudience, singletonOf, taskAudience;
import cydo.domain.tasks.model : TaskData, statusFilePromptVar;
import cydo.foundation.system.framing : prependTaskFraming;
import cydo.foundation.system.known_messages : KnownSystemMessageKind, sessionStartSubject, wrapKnownSystemMessage;
import cydo.foundation.text.template_functions : PromptConfigException;
import cydo.protocol : CydoMeta, ContentBlock, TaskOverrides, TaskPromptOutcome, TaskPromptPreview, TaskPromptsMessage,
	WsMessage, WsRequestType, extractContentText;
import cydo.runtime.config : CydoConfig;
import cydo.runtime.config.yaml : ConfigFileException;
import cydo.server.runtime_state : RuntimeState;
import cydo.server.task_settings : TaskSettings, validateTemplateOverrides;
import cydo.workflow.sessions.task_runner : LiveHistoryBinding, TaskSessionRunner;

package(cydo):

/// Run a prompt preparation step, which persists and publishes nothing.
/// Broken prompt configuration and file errors refuse the submission.
SubmissionOutcome preparePrompt(scope void delegate() prepare)
{
	import djinja.exception : JinjaException;

	try
		prepare();
	catch (TaskAgentUnavailable e)
		return SubmissionOutcome(e);
	catch (PrivilegedTaskOverrideRefusal e)
		return SubmissionOutcome(e);
	catch (PromptConfigException e)
		return SubmissionOutcome(e);
	catch (ConfigFileException e)
		return SubmissionOutcome(e);
	catch (JinjaException e)
		return SubmissionOutcome(e);
	catch (FileException e)
		return SubmissionOutcome(e);
	return SubmissionOutcome();
}

struct TaskPromptsHost
{
	ProjectRepoResolution delegate(string projectPath) projectRepo;
	void delegate(Client, Data) reply;
	RuntimeState runtimeState;
	TaskSettings taskSettings;
	TaskData* delegate(int tid) getTask;
	TaskAgent delegate(const TaskData* td) taskAgent;
	const(TaskSessionRunner.SessionBinding)* delegate(int tid) sessionBinding;
	const(TaskTypeDef)[] delegate(string projectPath) taskTypesForProject;
	const(UserEntryPointDef)[] delegate(string projectPath) entryPointsForProject;
	const(SingletonDef)[] delegate(string projectPath) singletonsForProject;
	string[] delegate(string projectPath) promptSearchPath;
	string delegate(const TaskData* td) outputPath;
	CydoMeta delegate(KnownSystemMessageKind kind, string subject, string[string] vars,
		string bodyVar) buildKnownSystemMessageMeta;
}

final class TaskPrompts
{
	private TaskPromptsHost host;

	this(TaskPromptsHost host)
	{
		this.host = host;
	}

	private ref const(CydoConfig) config() => host.runtimeState.config;

	void requestTaskPrompts(Client ws, WsMessage json)
	{
		auto description = jsonParse!string(json.content.json);
		TaskPromptsMessage result;
		result.tid = json.tid;
		try
		{
			auto td = host.getTask(json.tid);
			enforce(td !is null, "Task does not exist");
			host.taskSettings.validateSettingsWorkspace(td.workspace);
			auto entryPoints = host.entryPointsForProject(td.projectPath);
			auto ep = entryPoints.byName(td.entryPoint);
			auto agent = host.taskAgent(td).require();
			auto typeDef = host.taskTypesForProject(td.projectPath).byName(td.taskType);
			string role;
			try
			{
				TaskTemplateSource roleSource;
				role = renderTaskRolePrompt(td, typeDef, td.overrides.system_prompt_template, &roleSource);
				if (roleSource.text !is null || roleSource.overrideField.length > 0)
					result.system_prompt_template = roleSource.text;
				if (role !is null)
					result.system_prompt = TaskPromptPreview.rendered(role);
			}
			catch (PrivilegedTaskOverrideRefusal)
				result.system_prompt = TaskPromptPreview.refused();
			catch (Exception e)
				result.system_prompt = TaskPromptPreview.diagnostic(e.msg);

			try
			{
				auto rendered = renderFirstMessageTemplate(td, typeDef, description,
					ep is null ? null : ep.prompt_template, &result.first_message_template);
				const embedsRole = !agent.supportsDeveloperPrompt;
				if (embedsRole && (result.system_prompt.outcome == TaskPromptOutcome.refused
					|| result.system_prompt.outcome == TaskPromptOutcome.diagnostic))
					result.first_message = TaskPromptPreview.diagnostic("The embedded role is unavailable. See the System prompt tab.");
				else
				{
					ContentBlock[] firstMessage;
					CydoMeta[] metadata;
					frameSessionStartMessage(td, typeDef, [ContentBlock("text", description)],
						description, rendered, embedsRole ? role : null, firstMessage, metadata, true);
					auto first = extractContentText(firstMessage);
					result.first_message = TaskPromptPreview.rendered(first is null ? "" : first);
				}
			}
			catch (PrivilegedTaskOverrideRefusal)
				result.first_message = TaskPromptPreview.refused();
			catch (Exception e)
				result.first_message = TaskPromptPreview.diagnostic(e.msg);
		}
		catch (Exception e)
		{
			auto failure = TaskPromptPreview.diagnostic(e.msg);
			result.first_message = failure;
			result.system_prompt = failure;
		}
		host.reply(ws, Data(toJson(result).representation));
	}

	void validateFirstMessageOverride(const TaskData* task)
	{
		host.taskSettings.validateStoredTemplateOverrides(task,
			TaskOverrides(prompt_template: task.overrides.prompt_template), true);
	}

	private string renderFirstMessageTemplate(TaskData* td, const(TaskTypeDef)* typeDef,
		string textContent, string epTemplate, string* templateText = null)
	{
		validateFirstMessageOverride(td);
		if (typeDef is null && td.overrides.prompt_template.isNull)
			return textContent;
		auto def = typeDef is null ? TaskTypeDef(name: td.taskType) : *typeDef;
		auto source = resolvePromptSource(def, host.promptSearchPath(td.projectPath),
			epTemplate, td.overrides.prompt_template);
		if (templateText !is null && source.text !is null)
			*templateText = source.text;
		auto extraVars = ["tid": td.tid.to!string];
		if (auto singleton = singletonOf(*td, host.singletonsForProject(td.projectPath)))
		{
			extraVars["singleton"] = singleton.name;
			extraVars["steward_domain"] = singleton.steward_domain.strip;
		}
		return renderPromptSource(textContent, source, host.outputPath(td), extraVars);
	}

	void renderSessionStartMessage(TaskData* td, ContentBlock[] blocks,
		string textContent, string epTemplate, out ContentBlock[] messageToSend,
		out CydoMeta[] msgMeta)
	{
		auto typeDef = host.taskTypesForProject(td.projectPath).byName(td.taskType);
		auto rendered = renderFirstMessageTemplate(td, typeDef, textContent, epTemplate);
		auto role = taskSystemPromptForMessage(td, typeDef, td.overrides.system_prompt_template);
		frameSessionStartMessage(td, typeDef, blocks, textContent, rendered, role, messageToSend, msgMeta);
	}

	private void frameSessionStartMessage(TaskData* td, const(TaskTypeDef)* typeDef,
		ContentBlock[] blocks, string textContent, string rendered, string rolePrompt,
		out ContentBlock[] messageToSend, out CydoMeta[] msgMeta, bool preview = false)
	{
		import std.algorithm : filter;
		import std.array : array;

		messageToSend = blocks;
		if (typeDef is null && td.overrides.prompt_template.isNull && rolePrompt.length == 0)
			return;

		auto dirs = host.promptSearchPath(td.projectPath);
		auto repoPath = host.projectRepo(td.projectPath).repoPath;
		auto memory = preview ? readProjectMemory(typeDef, repoPath, dirs)
			: loadProjectMemory(typeDef, repoPath, dirs);
		rendered = prependTaskFraming(rendered, rolePrompt, memory);
		auto sessionStartMsgName = td.entryPoint.length > 0 ? td.entryPoint : td.taskType;
		auto subject = sessionStartSubject(sessionStartMsgName);
		// Preserve image blocks alongside the rendered text prompt.
		messageToSend = ContentBlock("text", wrapKnownSystemMessage(config.system_keyword,
			KnownSystemMessageKind.sessionStart, rendered, subject))
			~ blocks.filter!(b => b.type == "image").array;
		msgMeta = [host.buildKnownSystemMessageMeta(
			KnownSystemMessageKind.sessionStart, subject,
			["task_description": textContent], "task_description")];
	}

	string taskSystemPromptForMessage(const TaskData* td, const(TaskTypeDef)* typeDef,
		Nullable!string sourceOverride)
	{
		if (!hasTaskSystemPrompt(typeDef, sourceOverride))
			return null;
		auto selected = host.taskAgent(td);
		auto configured = selected.require();
		auto binding = host.sessionBinding(td.tid);
		auto agent = binding is null ? configured : cast(Agent) binding.agent;
		auto embedsRole = !agent.supportsDeveloperPrompt;
		auto role = renderTaskRolePrompt(td, typeDef, sourceOverride);
		return embedsRole ? role : null;
	}

	string renderTaskRolePrompt(const TaskData* td, const(TaskTypeDef)* typeDef,
		Nullable!string sourceOverride, TaskTemplateSource* sourceUsed = null,
		const(LiveHistoryBinding)* live = null)
	{
		if (!hasTaskSystemPrompt(typeDef, sourceOverride))
			return null;

		auto overrides = TaskOverrides(system_prompt_template: sourceOverride);
		if (live is null)
			host.taskSettings.validateStoredTemplateOverrides(td, overrides, false);
		else
			validateTemplateOverrides(overrides, false, live.agentName, td.workspace,
				live.allowPrivilegedTaskOverrides);
		auto def = typeDef is null ? TaskTypeDef(name: td.taskType) : *typeDef;
		auto taskTypes = host.taskTypesForProject(td.projectPath);
		auto entryPoints = host.entryPointsForProject(td.projectPath);
		auto projectSingletons = host.singletonsForProject(td.projectPath);
		auto singletons = singletonsOfferedTo(taskTypes, entryPoints, projectSingletons, def.name);
		const audience = taskAudience(td, id => host.getTask(id), taskTypes, entryPoints, projectSingletons);
		auto outputFile = host.outputPath(td);
		auto patched = applyTaskOverrides(copyTaskTypeDefinition(def), td.overrides);
		auto statusFile = statusFilePromptVar(patched, audience == TaskAudience.userFacing,
			audience == TaskAudience.singleton, outputFile);
		return loadTaskTypeSystemPrompt(def, taskTypes, def.name,
			host.promptSearchPath(td.projectPath), audience == TaskAudience.userFacing,
			config.suggestions, outputFile,
			extraVars: ["tid": td.tid.to!string], singletons: singletons, sourceOverride: sourceOverride,
			sourceUsed: sourceUsed, statusFile: statusFile);
	}

	/// Read a prompt template file from the prompt search path and substitute variables.
	string readPromptFile(string relativePath, string projectPath, string[string] vars)
	{
		auto source = loadTemplateText(relativePath, projectPath);
		enforce(source !is null, "Prompt file not found: " ~ relativePath);
		auto prompt = substituteVars(source, vars);
		return prompt.strip.length == 0 ? "" : prompt;
	}

	/// Read a prompt template file from the search path without variable substitution.
	string loadTemplateText(string templateName, string projectPath)
	{
		return promptTemplateSource(host.promptSearchPath(projectPath), templateName);
	}
}

version (unittest)
{
	import std.exception : assertThrown;
	import std.file : exists, mkdirRecurse, rmdirRecurse, write;
	import std.path : buildPath;

	import cydo.domain.task_types.catalog : TaskTypeCatalog;
	import cydo.foundation.system.known_messages : tryKnownSystemMessageMatch, KnownSystemMessageMatch;
	import cydo.foundation.testing : repositoryTestPath, TestDir;

	package(cydo.server) const(string)[] isKnownPromptParityAgent(string name)
	{
		import std.algorithm : canFind;

		return ["claude", "codex", "copilot", "pi"].canFind(name) ? [name] : null;
	}
}

unittest
{
	auto tmpScratch = TestDir("a");
	auto tmp = buildPath(tmpScratch.path, "cydo-app-empty-prompt");
	scope (exit)
	{
		if (exists(tmp))
			rmdirRecurse(tmp);
	}
	mkdirRecurse(buildPath(tmp, "prompts"));
	write(buildPath(tmp, "prompts", "blank.md"), "Blank prompt\n");
	write(buildPath(tmp, "prompts", "empty.md"), " \n\t");

	auto configScratch = TestDir("a");
	auto catalog = new TaskTypeCatalog(configScratch.path, tmp,
		buildPath(tmp, "task-types.yaml"), &isKnownPromptParityAgent);
	auto prompts = new TaskPrompts(TaskPromptsHost(projectRepo: path => ProjectRepoResolution(path, false), promptSearchPath: p => catalog.promptSearchPath(p)));
	assert(prompts.readPromptFile("prompts/empty.md", "", null) == "");
}

unittest
{
	import std.path : dirName;

	auto rootScratch = TestDir("a");
	auto root = buildPath(rootScratch.path, "cydo-app-missing-output-template");
	scope (exit) if (exists(root)) rmdirRecurse(root);

	auto configDir = buildPath(root, "config");

	auto bundled = repositoryTestPath("defs");
	assert(exists(buildPath(bundled, "gates", "missing_outputs.md")),
		"bundled missing-output template is required");
	auto catalog = new TaskTypeCatalog(configDir, bundled,
		buildPath(bundled, "task-types.yaml"), &isKnownPromptParityAgent);
	auto prompts = new TaskPrompts(TaskPromptsHost(projectRepo: path => ProjectRepoResolution(path, false), promptSearchPath: p => catalog.promptSearchPath(p)));
	auto project = buildPath(root, "project");
	mkdirRecurse(project);
	string details = "- /output/report.md\n- {{another_placeholder}}";
	auto body = prompts.readPromptFile("gates/missing_outputs.md", project,
		["missing_outputs": details]);
	assert(body == "Your task type declares outputs that were not produced:\n"
		~ details ~ "\n\n"
		~ "Please produce the missing output(s) before finishing. "
		~ "Write your report to your output file if you haven't already.\n\n"
		~ "Your earlier final message stays your result. End this turn with a one-line\n"
		~ "note about what you did in response to this check.\n");
	auto message = wrapKnownSystemMessage("SYSTEM",
		KnownSystemMessageKind.missingRequiredOutputs, body);
	assert(message == "[SYSTEM: Missing required outputs]\n\n" ~ body ~ "\n\n[/SYSTEM]");
	KnownSystemMessageMatch match;
	assert(tryKnownSystemMessageMatch("Missing required outputs", match));
	assert(match.kind == KnownSystemMessageKind.missingRequiredOutputs);

	auto userTemplate = buildPath(configDir, "defs", "gates", "missing_outputs.md");
	mkdirRecurse(dirName(userTemplate));
	write(userTemplate, "user {{missing_outputs}}");
	assert(prompts.readPromptFile("gates/missing_outputs.md", project,
		["missing_outputs": details]) == "user " ~ details);
	auto projectTemplate = buildPath(project, ".cydo", "defs", "gates", "missing_outputs.md");
	mkdirRecurse(dirName(projectTemplate));
	write(projectTemplate, "project one {{missing_outputs}}");
	assert(prompts.readPromptFile("gates/missing_outputs.md", project,
		["missing_outputs": details]) == "project one " ~ details);
	write(projectTemplate, "project two {{missing_outputs}}");
	assert(prompts.readPromptFile("gates/missing_outputs.md", project,
		["missing_outputs": details]) == "project two " ~ details);
	assertThrown!Exception(prompts.readPromptFile("gates/absent.md", project, null));
}

unittest
{
	import std.algorithm : canFind;
	import std.format : format;
	import std.path : dirName;
	import cydo.workflow.sessions.disk_usage : DiskEvaluation;
	import cydo.workflow.sessions.shared_tmp_runs : SharedTmpExclusivity;
	import cydo.workflow.sessions.yield_gates : DiskCleanupTrigger, checkDiskCleanupGate, diskCleanupVars;
	import cydo.runtime.storage.disk_usage : DiskCategory, DiskSymlink, DiskTopPath, DiskUnmeasured;
	import cydo.runtime.storage.nix_roots : NixClosureEntry, nixClosureLabel;
	import std.array : replace;
	import std.algorithm : endsWith;
	import std.typecons : Nullable;

	auto rootScratch = TestDir("a");
	auto root = buildPath(rootScratch.path, "cydo-app-disk-cleanup-template");
	if (exists(root)) rmdirRecurse(root);
	scope (exit) if (exists(root)) rmdirRecurse(root);
	auto configDir = buildPath(root, "config");
	auto bundled = repositoryTestPath("defs");
	assert(exists(buildPath(bundled, "gates", "disk_cleanup.md")));
	auto catalog = new TaskTypeCatalog(configDir, bundled,
		buildPath(bundled, "task-types.yaml"), &isKnownPromptParityAgent);
	auto prompts = new TaskPrompts(TaskPromptsHost(projectRepo: path => ProjectRepoResolution(path, false), promptSearchPath: p => catalog.promptSearchPath(p)));
	auto project = buildPath(root, "project");
	mkdirRecurse(project);
	DiskEvaluation minimal;
	minimal.usage.taskBytes = 12;
	minimal.usage.totalBytes = 12;
	auto minimalVars = checkDiskCleanupGate(minimal, 10,
		"/task", "/tmp/task", "/tmp", "/host-tmp/task", SharedTmpExclusivity.withOthers).get.message.vars;
	auto minimalBody = prompts.readPromptFile("gates/disk_cleanup.md", project, minimalVars);
	auto manualVars = diskCleanupVars(minimal, DiskCleanupTrigger.manual,
		"/task", "/tmp/task", "", "/host-tmp/task", Nullable!SharedTmpExclusivity.init);
	auto manualBody = prompts.readPromptFile("gates/disk_cleanup.md", project, manualVars);
	enum common =
		"\n" ~
		"Task directory /task: 12 bytes\n" ~
		"Signed total: 12 bytes\n" ~
		"\n" ~
		"No untracked files, unmeasured paths or Nix store links were found in these\n" ~
		"directories. Check for other scratch output this task created, if any.\n" ~
		"\n" ~
		"Apparent size overstates physical use of sparse files.\n" ~
		"\n" ~
		"Please remove files that are neither deliverables nor needed for further work\n" ~
		"toward the end goal. Retain required outputs, shared inputs, and needed build\n" ~
		"outputs. This request asks for your judgment; it does not demand deletion.\n";
	assert(minimalBody == ("Please review this task’s disk usage.\n" ~ common ~
		"Other independent requirements, such as missing outputs, still apply.\n\n" ~
		"Your earlier final message stays your result. End this turn with a one-line\n" ~
		"note about what you did in response to this check."), minimalBody);
	assert(manualBody == ("The user asked you to review this task’s disk usage.\n" ~ common ~
		"\nThis request does not change your task’s result or instructions. When you are\n" ~
		"done, end this turn with a one-line note about what you removed or kept, then\n" ~
		"continue as you were."), manualBody);
	auto scheduledVars = diskCleanupVars(minimal, DiskCleanupTrigger.scheduled,
		"/task", "/tmp/task", "", "/host-tmp/task", Nullable!SharedTmpExclusivity.init);
	auto scheduledBody = prompts.readPromptFile("gates/disk_cleanup.md", project, scheduledVars);
	assert(scheduledBody == ("CyDo’s daily disk usage check found files to review.\n" ~ common ~
		"\nBriefly note what you removed or kept, then continue as you were."), scheduledBody);
	assert(!minimalBody.endsWith("\n") && !manualBody.endsWith("\n") && !scheduledBody.endsWith("\n"));
	enum managedWorktreeSentence = "CyDo manages this worktree directory, so leave it in place and clean up only stray files inside it.";
	assert(!minimalBody.replace("\n", " ").canFind(managedWorktreeSentence), minimalBody);
	assert(minimalBody.canFind("Task directory /task: 12 bytes"));
	assert(minimalBody.canFind("Signed total: 12 bytes"));
	assert(minimalBody.replace("\n", " ").canFind("Apparent size overstates physical use of sparse files."));
	enum remainderLine = "Smaller untracked files elsewhere: 4, holding 9 apparent bytes in total.";
	foreach (optional; ["Temporary directory", "Shared temporary directory",
		"Largest paths to review for cleanup", "Paths whose size could not be measured",
		"Smaller untracked files",
		"chmod", "shared temporary total", nixClosureLabel,
		"does not guarantee reclamation", "fork-base blob size", "Deleted tracked files",
		"(none)", "{{", "{%", "\n\n\n"])
		assert(!minimalBody.canFind(optional), minimalBody);

	auto remainderOnly = minimal;
	remainderOnly.usage.remainingFileCount = 4;
	remainderOnly.usage.remainingFileBytes = 9;
	auto remainderVars = checkDiskCleanupGate(remainderOnly, 10,
		"/task", "/tmp/task", "/tmp", "/host-tmp/task", SharedTmpExclusivity.withOthers).get.message.vars;
	auto remainderBody = prompts.readPromptFile("gates/disk_cleanup.md", project, remainderVars);
	assert(remainderBody.canFind("Largest paths to review for cleanup:\n" ~ remainderLine),
		remainderBody);

	DiskEvaluation sharedTemporary;
	sharedTemporary.usage.sharedTemporaryBytes = 12;
	sharedTemporary.usage.totalBytes = 12;
	enum own = "These entries appeared in the shared temporary directory while this task";
	enum ownAndSubtasks = "These entries appeared in the shared temporary directory while only this";
	enum sharedWording = "Other tasks in this tree may have created some of them, so remove only files";
	auto wording = [
		SharedTmpExclusivity.alone: own,
		SharedTmpExclusivity.withDescendants: ownAndSubtasks,
		SharedTmpExclusivity.withOthers: sharedWording,
	];
	foreach (exclusivity, expected; wording)
	{
		auto attributionVars = checkDiskCleanupGate(sharedTemporary, 10,
			"/task", "/tmp/task", "/tmp", "/host-tmp/task", exclusivity).get.message.vars;
		auto body = prompts.readPromptFile("gates/disk_cleanup.md", project, attributionVars);
		assert(body.canFind("Shared temporary directory /tmp: 12 bytes"), body);
		foreach (candidate; wording.byValue)
			assert(body.canFind(candidate) == (candidate == expected), body);
		foreach (artifact; ["{{", "{%", "\n\n\n"])
			assert(!body.canFind(artifact), body);
	}

	DiskEvaluation zeroByteTemporary;
	zeroByteTemporary.usage.taskBytes = 12;
	zeroByteTemporary.usage.totalBytes = 12;
	zeroByteTemporary.usage.topPaths = [
		DiskTopPath(DiskCategory.temporary, "scratch", 15),
	];
	zeroByteTemporary.usage.unmeasured = [
		DiskUnmeasured(DiskCategory.sharedTemporary, "blocked", "Permission denied"),
	];
	auto zeroByteVars = checkDiskCleanupGate(zeroByteTemporary, 10,
		"/task", "/tmp/task", "/tmp", "/host-tmp/task", SharedTmpExclusivity.withOthers).get.message.vars;
	auto zeroByteBody = prompts.readPromptFile("gates/disk_cleanup.md", project, zeroByteVars);
	assert(zeroByteBody.canFind("Temporary directory /tmp/task: 0 bytes"));
	assert(zeroByteBody.canFind("15 temporary scratch"));
	assert(!zeroByteBody.canFind("Smaller untracked files"));
	assert(zeroByteBody.canFind("Shared temporary directory /tmp: 0 bytes"));
	assert(zeroByteBody.canFind("sharedTemporary /tmp/blocked"));
	assert(zeroByteBody.canFind("shared temporary total"));

	DiskEvaluation truncatedUnmeasured;
	foreach (index; 0 .. 10)
		truncatedUnmeasured.usage.unmeasured ~= DiskUnmeasured(
			DiskCategory.sharedTemporary, format("blocked-%d", index), "Permission denied");
	truncatedUnmeasured.usage.unmeasured ~= DiskUnmeasured(
		DiskCategory.temporary, "omitted-scratch", "Permission denied");
	auto truncatedVars = checkDiskCleanupGate(truncatedUnmeasured, 10,
		"/task", "/tmp/task", "/tmp", "/host-tmp/task", SharedTmpExclusivity.withOthers).get.message.vars;
	auto truncatedBody = prompts.readPromptFile("gates/disk_cleanup.md", project, truncatedVars);
	assert(truncatedBody.canFind("Shared temporary directory /tmp: 0 bytes"), truncatedBody);
	assert(truncatedBody.canFind("shared temporary total"), truncatedBody);
	assert(truncatedBody.canFind("sharedTemporary /tmp/blocked-9\n... and 1 more"), truncatedBody);
	assert(!truncatedBody.canFind("omitted-scratch"), truncatedBody);
	assert(!truncatedBody.canFind("Temporary directory /tmp/task"), truncatedBody);

	DiskEvaluation temporaryClosure;
	temporaryClosure.usage.symlinks = [
		DiskSymlink("/host-tmp/task/result", "/nix/store/example", ""),
	];
	temporaryClosure.nix.entries = [
		NixClosureEntry(["/host-tmp/task/result"], "/nix/store/example", 100),
	];
	auto closureVars = checkDiskCleanupGate(temporaryClosure, 10,
		"/task", "/tmp/task", "/tmp", "/host-tmp/task", SharedTmpExclusivity.withOthers).get.message.vars;
	auto closureBody = prompts.readPromptFile("gates/disk_cleanup.md", project, closureVars);
	assert(closureBody.canFind("100 /nix/store/example /tmp/task/result"), closureBody);
	assert(closureBody.canFind("Temporary directory /tmp/task: 0 bytes"), closureBody);

	DiskEvaluation evaluation;
	evaluation.hasForkWorktree = true;
	evaluation.usage.taskBytes = -10;
	evaluation.usage.temporaryBytes = 15;
	evaluation.usage.sharedTemporaryBytes = 7;
	evaluation.usage.totalBytes = 12;
	evaluation.usage.topPaths = [DiskTopPath(DiskCategory.temporary, "build{{x}}", 15)];
	evaluation.usage.remainingFileCount = 4;
	evaluation.usage.remainingFileBytes = 9;
	evaluation.usage.unmeasured = [
		DiskUnmeasured(DiskCategory.task, "blocked", "Permission denied"),
	];
	evaluation.usage.symlinks = [
		DiskSymlink("/host-tmp/nested/result", "../target", "nested/result"),
	];
	evaluation.nix.entries = [
		NixClosureEntry(["/task/result", "/host-tmp/nested/result"], "/nix/store/example", 100),
	];
	auto vars = checkDiskCleanupGate(evaluation, 10,
		"/task", "/tmp/task", "/tmp", "/host-tmp/task", SharedTmpExclusivity.withOthers).get.message.vars;
	vars["x"] = "must-not-expand";
	auto bundledBody = prompts.readPromptFile("gates/disk_cleanup.md", project, vars);
	assert(bundledBody.canFind("Task directory /task: -10 bytes"));
	assert(bundledBody.canFind("Temporary directory /tmp/task: 15 bytes"));
	assert(bundledBody.canFind("Shared temporary directory /tmp: 7 bytes"));
	assert(bundledBody.canFind("Signed total: 12 bytes"));
	assert(bundledBody.canFind("Largest paths to review for cleanup"));
	assert(bundledBody.canFind("15 temporary build{{x}}\n" ~ remainderLine), bundledBody);
	assert(!bundledBody.canFind("must-not-expand"));
	assert(!bundledBody.replace("build{{x}}", "").canFind("{{"));
	assert(bundledBody.canFind("Paths whose size could not be measured"));
	assert(bundledBody.canFind("task blocked"));
	assert(bundledBody.canFind("chmod -R u+rwx"));
	assert(bundledBody.canFind("shared temporary total"));
	assert(bundledBody.canFind("fork-base blob size"));
	assert(bundledBody.replace("\n", " ").canFind(managedWorktreeSentence), bundledBody);
	assert(bundledBody.replace("\n", " ").canFind("Apparent size overstates physical use of sparse files."));
	assert(bundledBody.canFind(nixClosureLabel));
	assert(bundledBody.canFind("100 /nix/store/example /task/result, /tmp/nested/result"));
	assert(!bundledBody.canFind("/host-tmp/nested/result"));
	auto nonIsolatedVars = checkDiskCleanupGate(evaluation, 10,
		"/task", "/host-tmp/task", "/host-tmp", "/host-tmp/task", SharedTmpExclusivity.withOthers).get.message.vars;
	auto nonIsolatedBody = prompts.readPromptFile("gates/disk_cleanup.md", project, nonIsolatedVars);
	assert(nonIsolatedBody.canFind("100 /nix/store/example /host-tmp/nested/result, /task/result"));
	assert(bundledBody.canFind("Retain required outputs, shared inputs, and needed build"));
	assert(!bundledBody.canFind("will not be repeated"));
	assert(bundledBody.canFind("Other independent requirements"));
	assert(bundledBody.canFind("does not guarantee reclamation"));
	auto userTemplate = buildPath(configDir, "defs", "gates", "disk_cleanup.md");
	mkdirRecurse(dirName(userTemplate));
	write(userTemplate, "user {{total_bytes}}");
	assert(prompts.readPromptFile("gates/disk_cleanup.md", project, vars) == "user 12");
	auto projectTemplate = buildPath(project, ".cydo", "defs", "gates", "disk_cleanup.md");
	mkdirRecurse(dirName(projectTemplate));
	write(projectTemplate, "project {{total_bytes}}");
	assert(prompts.readPromptFile("gates/disk_cleanup.md", project, vars) == "project 12");
	write(projectTemplate, "updated {{total_bytes}}");
	assert(prompts.readPromptFile("gates/disk_cleanup.md", project, vars) == "updated 12");
	assertThrown!Exception(prompts.readPromptFile("gates/missing-required-disk.md", project, vars));
}

unittest // An unknown task gets one reply with a diagnostic for each preview.
{
	import cydo.foundation.json : JSONFragment;
	import cydo.foundation.client : TestClient;
	import cydo.protocol : TaskPromptPreview, TaskPromptsMessage, WsMessage;
	import cydo.domain.tasks.model : TaskData;

	enum tid = 42;
	TaskTable tasks;
	auto prompts = new TaskPrompts(TaskPromptsHost(
		projectRepo: path => ProjectRepoResolution(path, false),
		getTask: id => id in tasks,
		reply: (ws, payload) => (cast(TestClient) ws).sendForTest(payload),
	));
	auto socket = new TestClient;
	scope (exit) socket.disconnect();

	prompts.requestTaskPrompts(socket, WsMessage(type: WsRequestType.request_task_prompts, tid: tid,
		content: JSONFragment(toJson(""))));

	assert(socket.sent.length == 1);
	auto reply = jsonParse!TaskPromptsMessage(socket.sent[0]);
	auto diagnostic = TaskPromptPreview.diagnostic("Task does not exist");
	assert(reply.type == "task_prompts");
	assert(reply.tid == tid);
	assert(reply.first_message == diagnostic);
	assert(reply.system_prompt == diagnostic);
}

unittest // Without a role source, prompt rendering needs no agent or session.
{
	import std.typecons : Nullable;
	import cydo.agent.resolver : TaskAgent;
	import cydo.domain.tasks.model : TaskData;
	import cydo.workflow.sessions.task_runner : TaskSessionRunner;

	auto prompts = new TaskPrompts(TaskPromptsHost(
		projectRepo: path => ProjectRepoResolution(path, false),
		taskAgent: delegate TaskAgent(const TaskData*) { assert(false, "Unexpected agent lookup"); },
		sessionBinding: delegate const(TaskSessionRunner.SessionBinding)*(int) { assert(false, "Unexpected session lookup"); },
	));
	auto task = TaskData(42, null, null);

	assert(prompts.taskSystemPromptForMessage(&task, null, Nullable!string.init) is null);
}

unittest // Singleton startup renders the task ID and steward variables into the first message.
{
	import std.algorithm : canFind;
	import std.file : readText, write;
	import std.path : buildPath, dirName;
	import cydo.foundation.testing : TestDir;
	import cydo.agent.resolver : TaskAgent, TaskAgentName, TaskAgentState;
	import cydo.domain.task_types.definition : SingletonAudience, packagedTaskTypesPath;
	import cydo.runtime.config : AgentConfig;
	import cydo.server.runtime_state : RuntimeStateHost;
	import cydo.server.task_settings : TaskSettingsHost;

	auto defsDir = dirName(packagedTaskTypesPath());
	auto scratch = TestDir("steward-prompt");
	write(buildPath(scratch.path, "steward.md"),
		readText(buildPath(defsDir, "prompts/steward.md")) ~ "\nTask {{ tid }}");
	auto stewardType = TaskTypeDef(name: "steward");
	auto docsSteward = SingletonDef("docs_steward", "steward", "prompts/steward.md",
		"Documentation steward", SingletonAudience(SingletonAudience.Kind.types, ["plan_mode", "oversee"]),
		"", "  User-facing documentation.  ");

	auto runtime = new RuntimeState("", RuntimeStateHost.init);
	runtime.testConfig.agents["claude"] = AgentConfig.init;
	auto settings = new TaskSettings(TaskSettingsHost(
		runtimeState: runtime,
		taskAgent: (const TaskData*) => TaskAgent(name: TaskAgentName(TaskAgentState.configured, "claude", "claude")),
	));
	auto prompts = new TaskPrompts(TaskPromptsHost(
		projectRepo: path => ProjectRepoResolution(path, false),
		runtimeState: runtime,
		taskSettings: settings,
		promptSearchPath: (string) => [scratch.path, defsDir],
		singletonsForProject: (string) => [docsSteward],
		outputPath: (const TaskData*) => "/tmp/out/output.md",
	));

	auto td = TaskData(7, "local", "/tmp/project");
	td.taskType = "steward";
	td.entryPoint = "docs_steward";
	auto rendered = prompts.renderFirstMessageTemplate(&td, &stewardType, "Start up.", "steward.md");
	assert(rendered.canFind("`docs_steward` steward"), rendered);
	assert(rendered.canFind("User-facing documentation."), rendered);
	assert(rendered.canFind("Start up."), rendered);
	assert(rendered.canFind("Task 7"), rendered);
}
