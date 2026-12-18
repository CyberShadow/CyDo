module cydo.cli.program;

import core.lifetime : move;

import std.file : exists, isFile, thisExePath;
import std.format : format;
import std.logger : tracef, infof, warningf, errorf, fatalf;
import std.process : environment;
import std.stdio : File, stderr;
import std.string : representation;

import ae.utils.funopt : funopt, funoptDispatch, funoptDispatchUsage, FunOptConfig, Option, Parameter, Switch;

import ae.net.asockets : socketManager, DisconnectType;
import ae.net.http.websocket : WebSocketAdapter;
import ae.sys.data : Data, setGCThreshold;
import ae.sys.dataset : DataVec;
import ae.sys.pidfile : createPidFile;
import cydo.foundation.json : JSONFragment, JSONOptional, JSONPartial, jsonParse, toJson;
import ae.utils.promise : Promise, resolve, reject;
import std.typecons : Nullable;
import ae.utils.promise.concurrency : threadAsync;

import cydo.mcp : McpResult;
import cydo.mcp.tools : LaunchedTask, ToolsBackend, ValidatedTask;
import cydo.workflow.workspace.archive_manager : ArchiveManager, ArchiveManagerHost, ArchiveTaskSnapshot;
import cydo.workflow.batch.registry : BatchHandle, BatchRegistry;
import cydo.web.client_hub : ClientHub;
static import cydo.web.tls;
import cydo.runtime.config.watcher : ConfigWatcher, ConfigWatcherHost;
import cydo.workflow.discovery.service : DiscoveryService, DiscoveryServiceHost,
	DiscoveryTaskSnapshot, ImportableTaskSpec;
import cydo.cli.open_matching : findOpenProjectName, pathIsUnderRoot;
import cydo.cli.initialize : initializeUserConfiguration;
import cydo.cli.tasktype_config : loadCliTaskTypes;
import cydo.foundation.platform.signals : initializeProcessSignals;
import cydo.foundation.process : raiseOpenFileLimit;
import cydo.runtime.config.paths : resolveConfigDir;
import cydo.runtime.config.yaml : yamlConfigDiagnostic;
import cydo.web.snapshots : buildAgentsList, buildNoticesList,
	buildTaskEntry, buildTasksList, buildTaskTypesList,
	buildTaskTypesListForProject, buildWorkspacesList;
import cydo.workflow.history.pipeline : HistoryBroadcastPlan, HistoryEventPipeline,
	HistoryEventPipelineHost;
import cydo.workflow.tasks.suggestions : buildSuggestionPrompt, suggestionTemplatePath, suggestionModelClass;
import cydo.workflow.history.jsonl_edit : replaceUserMessageContent;
import cydo.runtime.logging : installRobustLogger;
import cydo.workflow.questions.router : makeQuestionMessage;
import cydo.domain.policy.permissions : evaluatePermissionPolicy, makePermissionAllowJson, makePermissionDenyJson;
import cydo.domain.task_types.catalog : TaskTypeCatalog;
import cydo.workflow.sessions.task_runner : TaskSessionLaunch, TaskSessionRunner,
	TaskSessionRunnerHost;
import cydo.web.transport : McpCallbacks, RawSourceLookupResult, RawSourceLookupStatus,
	TransportAdapter, WebSocketCallbacks;
import cydo.domain.usage.tracker : AgentUsageTracker;
import cydo.mcp.tool_descriptions : checkConfiguredToolDescriptions, mcpToolDescriptionMaxChars;

import cydo.agent.resolver : checkedAgentExecutable, createConfiguredAgent, agentMembers, viewAgentName;
import cydo.agent.contract : Agent;
import cydo.protocol : BatchResultEnvelope, ContentBlock,
	ItemStartedEvent, SessionRateLimitEvent, TaskEventEnvelope, TaskEventSeqEnvelope, TranslatedEvent,
	UnconfirmedUserEventEnvelope, extractContentText, AskQuestion, TypeInfoEntry;
import cydo.agent.session : AgentSession;
import cydo.agent.terminal : TerminalProcess;
import cydo.runtime.config : AgentConfig, AgentDriver, CydoConfig, SandboxConfig, WorkspaceConfig;
import cydo.domain.storage.persistence : Durability, Persistence, openDatabase;
import cydo.runtime.launch.sandbox : cleanup, resolveExecutablePath, selectRuntimeDirBase;
import cydo.domain.task_types.definition : TaskTypeConfig, TaskTypeDef, ContinuationDef,
	OutputType, WorktreeMode, byName, isInteractive, loadTaskTypes,
	renderPrompt, renderContinuationPrompt, substituteVars,
	loadProjectMemory, resolveAgent;
import cydo.foundation.system.framing : tryParseSystemFraming, tryExtractSubject,
	stripTaskSystemPromptWrapper, ParsedSystemFraming, CompiledTemplate, compileTemplate,
	tryMatchTemplate, validateTemplateSource;
import cydo.foundation.system.known_messages : KnownSystemMessageKind, KnownSystemMessageMatch,
	handoffSubject, modeSwitchSubject, sessionStartSubject,
	subTaskWaitingForAnswerSubject, systemMessagePrefix, systemMessageSubject,
	taskPromptSubject, tryKnownSystemMessageMatch, wrapKnownSystemMessage;
import cydo.domain.tasks.model;
import cydo.workflow.workspace.worktree;
import cydo.server.app : App, initLogger, applyConfiguredLogLevel;
import cydo.server.config_resolution : loadRuntimeConfig;
import cydo.runtime.shutdown : setupShutdownPipe;

private Durability databaseDurability()
{
	import std.process : environment;

	return environment.get("CI", "").length ? Durability.fast : Durability.durable;
}

private string resolveTaskTypesPath()
{
	import ae.utils.path : findProgramDirectory;
	import std.path : buildPath;
	auto dir = findProgramDirectory("defs/task-types.yaml");
	if (dir is null)
	{
		warningf("Could not locate defs/task-types.yaml relative to binary");
		return "defs/task-types.yaml";
	}
	return buildPath(dir, "defs/task-types.yaml");
}

@JSONPartial
private struct ReplayMeta
{
	@JSONOptional string agentName;
	@JSONOptional string agentType;
	@JSONOptional string projectPath;
}

@("Suggestion replay splits CR-separated context and counts physical rows")
unittest
{
	import std.algorithm : canFind;
	import std.exception : collectException;

	string render(string context)
	{
		import std.string : splitLines;
		return buildSuggestionPrompt(context.splitLines(), "{{conversation}}", "context.jsonl").prompt;
	}

	enum first = `{"event":{"type":"item/started","item_type":"user_message","text":"First prompt"}}`;
	enum second = `{"event":{"type":"item/started","item_type":"user_message","text":"Second prompt"}}`;
	auto history = render(first ~ "\r" ~ second);
	assert(history.canFind("First prompt") && history.canFind("Second prompt"), history);
	auto error = collectException(render(first ~ "\r\r" ~ second ~ "\r{"));
	assert(error && error.msg.canFind("context.jsonl:4:"), error ? error.msg : "expected a parse error");
}

private string replayConfiguredAgentName(ReplayMeta meta, ref CydoConfig config)
{
	if (meta.agentName.length > 0)
		return meta.agentName;
	if (meta.agentType.length > 0)
		return meta.agentType;
	return viewAgentName(config, config.default_agent);
}

unittest
{
	import configy.attributes : SetInfo;

	CydoConfig config;
	config.default_agent = "codex";
	AgentConfig codex;
	codex.driver = SetInfo!AgentDriver(AgentDriver.codex, true);
	config.agents["codex"] = codex;
	AgentConfig workClaude;
	workClaude.driver = SetInfo!AgentDriver(AgentDriver.claude, true);
	config.agents["work-claude"] = workClaude;

	assert(replayConfiguredAgentName(ReplayMeta(agentName: "work-claude"), config)
		== "work-claude");
	assert(replayConfiguredAgentName(ReplayMeta(agentType: "work-claude"), config)
		== "work-claude");
	assert(replayConfiguredAgentName(ReplayMeta.init, config) == "codex");

	auto agent = createConfiguredAgent(config,
		replayConfiguredAgentName(ReplayMeta(agentType: "work-claude"), config));
	assert(agent.driver == AgentDriver.claude);
}

// Keep project route encoding in sync with web/src/routing.ts.
private string openRoutePath(string workspace, string projectName)
{
	import std.algorithm : map, splitter;
	import std.array : join;
	import std.uri : encodeComponent;

	if (workspace.length == 0 && projectName.length == 0)
		return "/";

	import cydo.protocol : WorkspaceRouteSegment;
	auto workspaceSegment = workspace.length == 0
		? cast(string) WorkspaceRouteSegment.syntheticWorkspace : workspace.encodeComponent;
	return "/" ~ workspaceSegment ~ "/" ~ projectName.splitter('/')
		.map!(component => component.encodeComponent).join(":");
}

@("Open encodes workspace and project route components")
unittest
{
	assert(openRoutePath(null, null) == "/");
	assert(openRoutePath("w #", null) == "/w%20%23/");
	assert(openRoutePath("w", "alpha:beta") == "/w/alpha%3Abeta");
	assert(openRoutePath("w", "hash#mark") == "/w/hash%23mark");
	assert(openRoutePath("w", "plain/child") == "/w/plain:child");
	assert(openRoutePath("w:/#", "a?/100% ") == "/w%3A%2F%23/a%3F:100%25%20");
	assert(openRoutePath(null, "/tmp/hash #") == "/-/:tmp:hash%20%23");
}

@("Suggestion replay uses the first pool member only for the default fallback")
unittest
{
	import configy.attributes : SetInfo;
	import cydo.runtime.config : AgentPoolConfig, PoolSpec;
	import cydo.protocol : PoolStrategy;

	CydoConfig config;
	AgentConfig claude;
	claude.driver = SetInfo!AgentDriver(AgentDriver.claude, true);
	config.agents["first"] = claude;
	config.agents["second"] = claude;
	config.agents.pools["shared"] = AgentPoolConfig(null,
		PoolSpec(["first", "second"], PoolStrategy.round_robin));
	config.default_agent = "shared";

	auto fallback = replayConfiguredAgentName(ReplayMeta.init, config);
	assert(fallback == "first");
	assert(createConfiguredAgent(config, fallback).driver == AgentDriver.claude);
	assert(replayConfiguredAgentName(ReplayMeta(agentName: "second"), config) == "second");
	assert(replayConfiguredAgentName(ReplayMeta(agentType: "second"), config) == "second");
}

private import core.sys.posix.termios : ECHO, TCSANOW, termios;

version (CRuntime_Musl)
{
	// Druntime lacks these termios bindings for musl.
	extern (C) private nothrow @nogc int tcgetattr(int, termios*);
	extern (C) private nothrow @nogc int tcsetattr(int, int, const scope termios*);
}
else
	private import core.sys.posix.termios : tcgetattr, tcsetattr;

private struct PasswordPrompt
{
	import core.sys.posix.signal : SIGHUP, SIGINT, SIGPIPE, SIGQUIT, SIGTERM;
	import core.sys.posix.unistd : STDIN_FILENO;

	private enum terminatingSignals = [SIGINT, SIGQUIT, SIGHUP, SIGTERM, SIGPIPE];
	private static __gshared termios original;

	extern (C) private static nothrow @nogc void restoreOnSignal(int signum)
	{
		import core.stdc.signal : raise;

		tcsetattr(STDIN_FILENO, TCSANOW, &original);
		// SA_RESETHAND has restored the default disposition. The signal
		// stays pending until this handler returns.
		raise(signum);
	}

	static char[] read()
	{
		import core.sys.posix.signal : SA_RESETHAND, SIGTTOU, sigaction, sigaction_t,
			sigaddset, sigemptyset;
		import std.exception : enforce, errnoEnforce;
		import std.stdio : stdin;

		errnoEnforce(tcgetattr(STDIN_FILENO, &original) == 0, "Read terminal settings");
		sigaction_t action;
		action.sa_handler = &restoreOnSignal;
		action.sa_flags = SA_RESETHAND;
		sigemptyset(&action.sa_mask);
		foreach (signum; terminatingSignals)
			sigaddset(&action.sa_mask, signum);
		sigaddset(&action.sa_mask, SIGTTOU);

		// Arm every signal handler before changing the terminal. Scope exit
		// restores the terminal before restoring the old signal dispositions.
		sigaction_t[terminatingSignals.length] previous;
		size_t installed;
		scope (exit)
			foreach (i; 0 .. installed)
				errnoEnforce(sigaction(terminatingSignals[i], &previous[i], null) == 0,
					"Restore password prompt signal disposition");
		foreach (i, signum; terminatingSignals)
		{
			errnoEnforce(sigaction(signum, &action, &previous[i]) == 0,
				"Install password prompt signal handler");
			++installed;
		}

		auto hidden = original;
		hidden.c_lflag &= ~ECHO;
		scope (exit)
			errnoEnforce(tcsetattr(STDIN_FILENO, TCSANOW, &original) == 0,
				"Restore terminal echo");
		errnoEnforce(tcsetattr(STDIN_FILENO, TCSANOW, &hidden) == 0, "Disable terminal echo");

		stderr.write("New password: ");
		stderr.flush();
		char[] password;
		stdin.readln(password, '\n');
		stderr.writeln();

		stderr.write("Confirm password: ");
		stderr.flush();
		char[] confirmation;
		stdin.readln(confirmation, '\n');
		stderr.writeln();
		enforce(password == confirmation, "Passwords do not match.");
		return password;
	}
}

@(`CyDo backend and tooling.`)
struct Program
{
static:
	@(`Internal command that reads a shown file inside a task's sandbox.`)
	void readShownFile(Parameter!(string, "Absolute file path.") path)
	{
		import core.stdc.stdlib : exit;
		import std.stdio : stdout;
		import cydo.workflow.show : readShowableEntry;

		try
		{
			auto entry = readShowableEntry(path);
			stdout.writeln(entry.kind);
			stdout.rawWrite(entry.payload);
		}
		catch (Exception e)
		{
			stderr.writeln(e.msg);
			exit(1);
		}
	}

	@(`Internal command that reads a Git commit inside a task's sandbox.`)
	void readGitCommit(Parameter!(string, "Commit hash.") hash,
		Parameter!(string[], "Absolute repository paths.") repositories)
	{
		import core.stdc.stdlib : exit;
		import std.stdio : stdout;
		import cydo.foundation.json : toJson;
		import cydo.workflow.git_view : readGitCommitView, sandboxGitPath;

		initializeProcessSignals();
		try stdout.write(toJson(readGitCommitView(sandboxGitPath(), hash, repositories)));
		catch (Exception e)
		{
			stderr.writeln(e.msg);
			exit(1);
		}
	}

	@(`Internal command that reads a Git file diff inside a task's sandbox.`)
	void readGitDiff(Parameter!(string, "Absolute repository path.") repository,
		Parameter!(string, "Full commit hash.") commit,
		Parameter!(string, "Relative file path.") path,
		Parameter!(string, "Old Git file mode.") oldMode,
		Parameter!(string, "New Git file mode.") newMode,
		Parameter!(string, "Old object ID.") oldOid,
		Parameter!(string, "New object ID.") newOid,
		Parameter!(string[], "Optional old file path.") oldPath)
	{
		import core.stdc.stdlib : exit;
		import std.exception : enforce;
		import std.stdio : stdout;
		import cydo.foundation.json : toJson;
		import cydo.workflow.git_view : GitCommitFileQuery, readGitFileDiff, sandboxGitPath;

		initializeProcessSignals();
		try
		{
			enforce(oldPath.length <= 1, "expected at most one old path");
			enforce(!oldPath.length || oldPath[0].length, "expected a non-empty relative git path without NUL");
			stdout.write(toJson(readGitFileDiff(sandboxGitPath(), GitCommitFileQuery(repository, commit, path,
				oldMode, newMode, oldOid, newOid, oldPath.length ? oldPath[0] : null))));
		}
		catch (Exception e)
		{
			stderr.writeln(e.msg);
			exit(1);
		}
	}

	@(`Internal command that reads Git commit subjects inside a task's sandbox.`)
	void readGitSubjects(Parameter!(string, "Reference indices as JSON.") references,
		Parameter!(string[], "Absolute repository paths.") repositories)
	{
		import core.stdc.stdlib : exit;
		import std.stdio : stdout;
		import cydo.foundation.json : jsonParse, toJson;
		import cydo.workflow.git_view : GitSubjectsCommand, GitSubjectsCommandReference,
			readGitSubjects, sandboxGitPath;

		initializeProcessSignals();
		try
		{
			// Known limit: ae jsonParse gives absent fields their default values.
			auto command = GitSubjectsCommand(repositories, jsonParse!(GitSubjectsCommandReference[])(references));
			stdout.write(toJson(readGitSubjects(sandboxGitPath(), command)));
		}
		catch (Exception e)
		{
			stderr.writeln(e.msg);
			exit(1);
		}
	}

	version (linux)
	{
		@(`Internal command that reads a file beneath a directory inside a task's sandbox.`)
		void readContentFile(Parameter!(string, "Absolute directory path.") root,
			Parameter!(string, "Relative file path.") relative)
		{
			import core.stdc.stdlib : exit;
			import std.stdio : stdout;
			import cydo.workflow.show : readContentFile;

			try stdout.rawWrite(readContentFile(root, relative));
			catch (Exception e)
			{
				stderr.writeln(e.msg);
				exit(1);
			}
		}
	}

	@(`Install documented user configuration templates.`)
	void init()
	{
		import std.stdio : writeln;

		initializeUserConfiguration(resolveConfigDir());
		writeln("Run cydo passwd to set a password for signing in.");
	}

	@(`Set the password for signing in to CyDo and apply it to the running server.`)
	void passwd()
	{
		import core.sys.posix.unistd : STDIN_FILENO, isatty;
		import cydo.auth.credential : hashPassword, saveCredential;
		import cydo.web.control : CredentialReload, requestCredentialReload;
		import std.stdio : stdin, writeln;

		char[] password;
		if (isatty(STDIN_FILENO))
			password = PasswordPrompt.read();
		else
			stdin.readln(password, '\n');

		if (password.length && password[$ - 1] == '\n')
			password = password[0 .. $ - 1];
		auto credential = hashPassword(password);
		saveCredential(credential);
		auto runtimeBase = selectRuntimeDirBase(environment.get("XDG_RUNTIME_DIR", ""));
		final switch (requestCredentialReload(runtimeBase))
		{
			case CredentialReload.serverStopped:
				writeln("Password saved. Start the server to apply it.");
				break;
			case CredentialReload.applied:
				writeln("Password saved and applied to the running server. Other sessions were signed out.");
				break;
			case CredentialReload.authDisabled:
				writeln("Password saved. The server is running with CYDO_AUTH=disabled. "
					~ "Restart it without CYDO_AUTH=disabled to use the password.");
				break;
			case CredentialReload.unchanged:
				writeln("Password saved. The running server's credential is unchanged.");
				break;
		}
	}

	@(`Start the CyDo backend.`)
	void server(Switch!"Pause in-flight tasks after restart" noResumeTasks)
	{
		// Avoid frequent full collections from Data allocations during broadcasts.
		setGCThreshold(256 * 1024 * 1024);
		initializeProcessSignals();
		initLogger();
		raiseOpenFileLimit();
		auto app = new App(resolveConfigDir());
		app.start(databaseDurability(), noResumeTasks.value);

		// Install signal-safe SIGTERM/SIGINT handlers using a self-pipe.
		//
		// ae.net.shutdown (and ae.sys.shutdown) calls thread_suspendAll() inside
		// the signal handler to acquire the GC lock before invoking callbacks.
		// When SIGTERM fires while the main thread holds the GC lock (e.g. during
		// a GC allocation), thread_suspendAll() deadlocks and App.shutdown() is
		// never called, leaving the event loop hanging indefinitely.
		//
		// Instead we bypass that mechanism entirely: a raw POSIX signal handler
		// writes one byte to a pipe (write(2) is async-signal-safe), and a daemon
		// FileConnection on the read end calls app.shutdown() from inside the
		// event loop thread — no GC lock involved.
		setupShutdownPipe(&app.shutdown, &app.forceKillAgents);

		socketManager.loop();
	}

	/// Run the MCP server.
	void mcpServer()
	{
		import cydo.mcp.server : runMcpServer;
		runMcpServer();
	}

	version (linux)
	{
		@(`Execute a command, acting as sandbox init when running as PID 1.`)
		void sandboxInit(
			Option!(int, "File descriptor for reporting exec errors.", "FD") execStatusFd = -1,
			Option!(bool, "Give the command a supervising parent below PID 1.") requireNonInitParent = false,
			Option!(int[], "Keep this descriptor open across exec; mark all other descriptors ≥3 close-on-exec.", "FD") keepFd = null,
			Option!(ulong, "Set the soft open file limit.", "N") openFileLimit = 0,
			Option!(ulong, "Set the address space limit in bytes.", "N") addressSpaceLimit = 0,
			Option!(ulong, "Set the CPU time limit in seconds.", "N") cpuTimeLimit = 0,
			Option!(ulong, "Set the file size limit in bytes.", "N") fileSizeLimit = 0,
			immutable(string)[] command = null)
		{
			import cydo.runtime.launch.sandbox_init : SandboxInitOptions, runSandboxInit;

			runSandboxInit(SandboxInitOptions(execStatusFd, requireNonInitParent, keepFd,
				openFileLimit, addressSpaceLimit, cpuTimeLimit, fileSizeLimit), command);
		}

		@("Hold a memory scope populated until stdin closes (internal).")
		void scopeHolder()
		{
			import cydo.runtime.launch.scope_holder : runScopeHolder;
			runScopeHolder();
		}

		@(`Convert a HEIC/HEIF still image from stdin to JPEG on stdout.`)
		void convertImage()
		{
			import core.stdc.stdlib : exit;
			import std.array : appender;
			import std.stdio : stdin, stdout;

			import cydo.runtime.image.converter : HeicConverter, createHeicConverter, maxHeicInputBytes;
			import cydo.runtime.image.heif : isHeifStill;
			import cydo.runtime.launch.sandbox_resolver : globalUsesBwrap;

			initializeProcessSignals();
			auto input = appender!(immutable(ubyte)[]);
			foreach (chunk; stdin.byChunk(64 * 1024))
			{
				if (chunk.length > maxHeicInputBytes - input.data.length)
				{
					stderr.writeln("too large");
					exit(1);
				}
				input.put(chunk);
			}
			if (!isHeifStill(input.data))
			{
				stderr.writeln("not a HEIC/HEIF still image");
				exit(1);
			}

			HeicConverter converter;
			bool failed;
			auto runtimeBase = selectRuntimeDirBase(environment.get("XDG_RUNTIME_DIR", ""));
			converter = createHeicConverter(globalUsesBwrap(loadRuntimeConfig(resolveConfigDir()).sandbox), runtimeBase, {
				if (!converter.status.available)
					return;
				converter.toJpeg(input.data).then((immutable(ubyte)[] jpeg) {
					stdout.rawWrite(jpeg);
				}).except((Exception e) {
					stderr.writeln(e.msg);
					failed = true;
				}).ignoreResult();
			});
			socketManager.loop();
			if (!converter.status.available)
			{
				stderr.writeln(converter.status.reason);
				exit(1);
			}
			if (failed)
				exit(1);
		}
	}

	@(`Simulate task type workflow.`)
	void simulate(
		Option!(string, "Project directory (defaults to the current Git checkout root).") project = null,
	)
	{
		import cydo.cli.tasktype_tooling : runSimulator;
		string[] promptDirs;
		auto configDir = resolveConfigDir();
		auto taskTypes = loadCliTaskTypes(configDir, resolveTaskTypesPath(), project, promptDirs);
		auto config = loadRuntimeConfig(configDir);
		runSimulator(taskTypes, promptDirs,
			(string name) => agentMembers(config, name));
	}

	@(`Generate Graphviz dot output for task types.`)
	void dot(
		Option!(string, "Project directory (defaults to the current Git checkout root).") project = null,
	)
	{
		import cydo.cli.tasktype_tooling : runDot;
		string[] promptDirs;
		auto configDir = resolveConfigDir();
		auto taskTypes = loadCliTaskTypes(configDir, resolveTaskTypesPath(), project, promptDirs);
		auto config = loadRuntimeConfig(configDir);
		runDot(taskTypes, promptDirs,
			(string name) => agentMembers(config, name));
	}

	@(`Dump agent context for a task type. Without --workspace, workspace selection is approximated by the first containing root. The backend uses discovery, which honors exclusions and workspace order. Pass --workspace for an exact workspace preview.`)
	void dumpContext(
		Parameter!(string, "Task type name.") typeName,
		Option!(string, "Project directory (defaults to the current Git checkout root).") project = null,
		Option!(string, "Workspace name to preview.") workspace = null,
		Option!(string, "Agent name to preview. Defaults to the entry task type's agent policy, or the workspace or global default for other task types.") agent = null,
	)
	{
		import cydo.cli.tasktype_context : runDumpContext;
		string[] promptDirs;
		string projectPath;
		auto configDir = resolveConfigDir();
		auto taskTypes = loadCliTaskTypes(configDir, resolveTaskTypesPath(), project, promptDirs, &projectPath);
		auto config = loadRuntimeConfig(configDir);
		runDumpContext(taskTypes, promptDirs, typeName, config, projectPath, workspace, agent);
	}

	@(`Check rendered MCP tool descriptions against the shared length policy.`)
	void checkToolDescriptions(
		Option!(size_t, "Maximum top-level tool description length in characters.") maxDescriptionChars = mcpToolDescriptionMaxChars,
	)
	{
		import core.stdc.stdlib : exit;
		import std.stdio : stderr, writeln;

		if (maxDescriptionChars > mcpToolDescriptionMaxChars)
		{
			stderr.writefln("Error: --max-description-chars may not exceed %s",
				mcpToolDescriptionMaxChars);
			exit(1);
		}

		// The tool-descriptions check measures shipped definitions independently of local configuration.
		auto taskTypesPath = resolveTaskTypesPath();
		TaskTypeConfig config;
		try
			config = loadTaskTypes(taskTypesPath);
		catch (Exception e)
		{
			stderr.writefln("Error loading %s: %s", taskTypesPath, yamlConfigDiagnostic(e));
			exit(1);
		}

		auto violations = checkConfiguredToolDescriptions(config, maxDescriptionChars);
		foreach (ref violation; violations)
			stderr.writefln("%s: %s description is %s chars (max %s)",
				violation.taskType, violation.toolName, violation.actualChars,
				violation.maxChars);
		if (violations.length > 0)
			exit(1);

		writeln("All rendered CyDo tool descriptions are within the limit.");
	}

	/// Discover projects in a workspace.
	void discover(
		Parameter!(string, "Workspace root path.") root,
		Parameter!(string, "Workspace name.") name,
		Parameter!(string, "is_project expression (djinja).") isProjectExpr,
		Parameter!(string, "recurse_when expression (djinja).") recurseWhenExpr,
		Parameter!(immutable(string)[], "Patterns to exclude.") exclude = null,
	)
	{
		import cydo.workflow.discovery.scanner : runDiscover;
		runDiscover(root, name, isProjectExpr, recurseWhenExpr, cast(string[]) exclude);
	}

	@(`Open CyDo in a browser using a one-time sign-in link from the running server.`)
	void open(
		Parameter!(string, "Path to open.") path = null,
	)
	{
		import cydo.runtime.config : ProjectDiscoveryConfig, loadConfig;
		import cydo.workflow.discovery.scanner : discoverProjects;
		import std.file : getcwd;
		import cydo.foundation.platform.path : canonicalProjectPath;
		import std.process : browse, execute;
		import cydo.foundation.platform.process : prepareProcessStdio, ProcessSpec, spawnAttached;
		import std.string : strip;
		import cydo.web.control : requestLoginLink;

		auto config = loadConfig(resolveConfigDir());

		// Determine target directory
		string targetDir = canonicalProjectPath(path.length > 0 ? path : getcwd());

		// Discover workspace and project for targetDir
		string workspace;
		string projectName;

		foreach (ref ws; config.workspaces)
		{
			auto wsRoot = ws.root;

			// Check if targetDir is under this workspace root
			if (!pathIsUnderRoot(targetDir, wsRoot))
				continue;

			// Run discovery for this workspace
			auto projects = discoverProjects(wsRoot, ws.name, ws.exclude, ws.project_discovery);

			// Find the project that contains targetDir (longest match)
			auto bestName = findOpenProjectName(targetDir, projects);

			if (bestName.length > 0)
			{
				workspace = ws.name;
				projectName = bestName;
				break;
			}

			// targetDir is under workspace but not a discovered project —
			// still use this workspace (will open at workspace level)
			workspace = ws.name;
			break;
		}

		auto runtimeBase = selectRuntimeDirBase(environment.get("XDG_RUNTIME_DIR", ""));
		auto url = requestLoginLink(openRoutePath(workspace, projectName), runtimeBase);

		// Try chromium --app mode first, fall back to browse()
		auto chromiumResult = execute(["which", "chromium"]);
		if (chromiumResult.status == 0)
		{
			auto chromiumPath = chromiumResult.output.strip();
			auto launch = ProcessSpec([chromiumPath, "--app=" ~ url]);
			auto io = prepareProcessStdio(launch);
			spawnAttached(launch, io);
		}
		else
			browse(url);
	}

	@(`Replay suggestion generation from a debug dump directory.`)
	void replaySuggestions(
		Parameter!(string, "Path to suggestion debug dump directory.") dumpDir,
	)
	{
		initializeProcessSignals();

		import std.file : exists, readText;
		import std.path : buildPath;
		import cydo.foundation.json : jsonParse;
		import cydo.agent.contract : Agent;
		import std.string : splitLines;
		import cydo.runtime.launch.sandbox : prepareProcessLaunch;
		import cydo.runtime.launch.types : AgentScopeHost, ProcessLaunch;
		import cydo.runtime.config : agentLimitsConfigured;
		import cydo.workflow.history.native_history : ConfiguredNativeHistoryContext, resolveNativeHistoryContext;

		initLogger();
		auto configDir = resolveConfigDir();
		auto config = loadRuntimeConfig(configDir);
		applyConfiguredLogLevel(config.log_level);

		if (agentLimitsConfigured(config))
			infof("Agent limits are not applied to agents launched by `cydo %s`", "replay-suggestions");

		// Verify required files exist
		auto metaPath = buildPath(dumpDir, "meta.json");
		auto contextPath = buildPath(dumpDir, "context.jsonl");
		if (!exists(metaPath))
		{
			stderr.writeln("Error: meta.json not found in ", dumpDir);
			import core.stdc.stdlib : exit;
			exit(1);
		}
		if (!exists(contextPath))
		{
			stderr.writeln("Error: context.jsonl not found in ", dumpDir);
			import core.stdc.stdlib : exit;
			exit(1);
		}

		// Parse meta.json
		auto meta = jsonParse!ReplayMeta(readText(metaPath));

		import std.path : dirName;
		import cydo.domain.task_types.catalog : discoverTaskTypeLayers;
		import cydo.domain.task_types.definition : promptTemplateSource;
		auto taskTypesPath = resolveTaskTypesPath();
		auto layers = discoverTaskTypeLayers(configDir, dirName(taskTypesPath), taskTypesPath, meta.projectPath);
		auto templateText = promptTemplateSource(layers.promptDirs, suggestionTemplatePath);
		if (templateText is null)
		{
			stderr.writeln("Error: prompt file not found: ", suggestionTemplatePath);
			import core.stdc.stdlib : exit;
			exit(1);
		}
		auto built = buildSuggestionPrompt(readText(contextPath).splitLines(), templateText, contextPath);
		stderr.writeln("=== Abbreviated Context ===");
		stderr.writeln(built.history);
		stderr.writeln("===========================");

		auto selectedAgentName = replayConfiguredAgentName(meta, config);
		Agent agent;
		ProcessLaunch launch;
		try
		{
			agent = createConfiguredAgent(config, selectedAgentName);
			auto context = ConfiguredNativeHistoryContext(selectedAgentName, "", "", false);
			auto runtimeBase = selectRuntimeDirBase(environment.get("XDG_RUNTIME_DIR", ""));
			auto resolved = resolveNativeHistoryContext(config, agent, context, Nullable!AgentScopeHost.init, runtimeBase);
			launch = prepareProcessLaunch(resolved.sandbox, resolved.rule,
				resolved.profile, "", checkedAgentExecutable(agent, resolved.sandbox));
		}
		catch (Exception e)
		{
			stderr.writeln("Error: ", e.msg);
			import core.stdc.stdlib : exit;
			exit(1);
		}

		// Run the one-shot and print result to stdout
		bool failed;
		try
		{
			// A concurrently running daemon owns its own app-server.
			// This is equivalent to running codex by hand.
			auto handle = agent.completeOneShot(built.prompt, suggestionModelClass, launch, "");
			handle.then((string result) {
				import std.stdio : writeln;
				if (result.length == 0)
					stderr.writeln("Warning: got empty response from agent");
				writeln(result);
			}).except((Exception e) {
				stderr.writeln("Error: ", e.msg);
				failed = true;
			}).finish({
				cleanup(launch.sandbox);
			}).ignoreResult();
		}
		catch (Exception e)
		{
			cleanup(launch.sandbox);
			stderr.writeln("Error: ", e.msg);
			import core.stdc.stdlib : exit;
			exit(1);
		}

		socketManager.loop();

		if (failed)
		{
			import core.stdc.stdlib : exit;
			exit(1);
		}
	}

	@(`Export tasks as a self-contained HTML file.`)
	void exportHtml(
		Parameter!(int[], "Task IDs to export.") tids,
		Option!(string, "Output file path (default: export.html).") output = "export.html",
		Option!(string, "Project directory (defaults to the current Git checkout root).") project = null,
	)
	{
		initializeProcessSignals();

		import std.file : write;
		import std.format : format;
		import std.path : buildPath;

		import ae.utils.path : findProgramDirectory;

		import cydo.workflow.exporter.html : buildExportHtml, collectTaskTree, exportTaskData;
		import cydo.domain.storage.persistence : Durability, Persistence, openDatabase;

		if (tids.length == 0)
		{
			stderr.writeln("Error: at least one task ID is required");
			import core.stdc.stdlib : exit;
			exit(1);
		}

		// Locate the export HTML template
		auto baseDir = findProgramDirectory("defs/task-types.yaml");
		if (baseDir is null)
		{
			stderr.writeln("Error: could not locate application directory");
			import core.stdc.stdlib : exit;
			exit(1);
		}
		auto templatePath = buildPath(baseDir, "web/dist-export/export.html");

		string[] promptDirs;
		auto configDir = resolveConfigDir();
		auto taskTypeConfig = loadCliTaskTypes(configDir, buildPath(baseDir, "defs/task-types.yaml"), project, promptDirs);

		// Open database
		Persistence persistence;
		try
			persistence = openDatabase(databaseDurability());
		catch (Exception e)
		{
			stderr.writeln("Error: could not open database: ", e.msg);
			import core.stdc.stdlib : exit;
			exit(1);
		}

		// Collect task tree
		auto taskRows = collectTaskTree(persistence, tids);
		if (taskRows.length == 0)
		{
			stderr.writeln("Error: no tasks found for the given IDs");
			import core.stdc.stdlib : exit;
			exit(1);
		}

		// Check for invalid TIDs
		bool[int] foundTids;
		foreach (ref t; taskRows)
			foundTids[t.tid] = true;
		foreach (tid; tids)
			if (tid !in foundTids)
				stderr.writeln("Warning: task ID ", tid, " not found in database");

		TypeInfoEntry[] typeInfo;
		foreach (ref def; taskTypeConfig.types)
			typeInfo ~= TypeInfoEntry(def.name, def.icon);

		// Export task data as JSON
		auto config = loadRuntimeConfig(configDir);
		auto allRows = persistence.loadTasks();
		TaskData[int] allTasks;
		foreach (ref row; allRows)
		{
			auto task = TaskData(row.tid, row.workspace, row.projectPath);
			task.agentName = row.agentName;
			task.agentSessionId = row.agentSessionId;
			task.worktreeTid = row.worktreeTid;
			allTasks[row.tid] = move(task);
		}
		auto runtimeBase = selectRuntimeDirBase(environment.get("XDG_RUNTIME_DIR", ""));
		string jsonData;
		try
			jsonData = exportTaskData(taskRows, config, &allTasks, runtimeBase, typeInfo);
		catch (Exception e)
		{
			stderr.writeln("Error: ", e.msg);
			import core.stdc.stdlib : exit;
			exit(1);
		}

		// Inject data and write output
		auto html = buildExportHtml(templatePath, jsonData);
		write(output, html);
		stderr.writeln(format!"Exported %d task(s) to %s"(taskRows.length, output));
	}
}

/// Self-pipe shutdown: installs signal handlers that write to a pipe; a
void usageFun(string usage)
{
	stderr.writeln(usage, funoptDispatchUsage!Program);
}

void dispatch(
	Parameter!(string, "Action to perform (see list below)") action = "server",
	immutable(string)[] actionArguments = null,
)
{
	funoptDispatch!Program([thisExePath, action] ~ actionArguments);
}

void run(string[] args)
{
	import configy.exceptions : ConfigException;
	import core.stdc.stdlib : exit;
	import cydo.runtime.launch.sandbox_materialization : RuntimeDirectoryError;
	import cydo.runtime.launch.control_directory : ControlError;
	import dyaml.exception : MarkedYAMLException;

	enum config = () { import std.getopt : config; FunOptConfig c; c.getoptConfig = [config.stopOnFirstNonOption]; return c; }();
	try
		funopt!(dispatch, config, usageFun)(args);
	catch (Exception e)
	{
		if (cast(ControlError) e || cast(RuntimeDirectoryError) e)
		{
			stderr.writeln(e.msg);
			exit(1);
		}
		if (cast(ConfigException) e || cast(MarkedYAMLException) e)
			// Uncaught, the exception is reported through its message.
			throw new Exception(yamlConfigDiagnostic(e), e.file, e.line);
		throw e;
	}
}
