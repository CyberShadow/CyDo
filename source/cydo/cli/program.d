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
import cydo.foundation.client : Client;
import ae.sys.data : Data, setGCThreshold;
import ae.sys.dataset : DataVec;
import ae.sys.pidfile : createPidFile;
import cydo.foundation.json : JSONFragment, jsonParse, toJson;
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
import cydo.cli.initialize : configTemplate, initializeUserConfiguration, taskTypesTemplate;
import cydo.cli.tasktype_config : loadCliTaskTypes;
import cydo.foundation.platform.signals : initializeProcessSignals, onShutdownRequested, ShutdownController;
import cydo.foundation.process : raiseOpenFileLimit;
import cydo.runtime.config.paths : resolveConfigDir;
import cydo.runtime.config.yaml : yamlConfigDiagnostic;
import cydo.web.snapshots : buildAgentsList, buildNoticesList,
	buildTasksList, buildTaskTypesList,
	buildTaskTypesListForProject, buildWorkspacesList;
import cydo.workflow.history.pipeline : HistoryBroadcastPlan, HistoryEventPipeline,
	HistoryEventPipelineHost;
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

import cydo.agent.resolver : agentLeaves;
import cydo.agent.contract : Agent;
import cydo.protocol : BatchResultEnvelope, ContentBlock,
	ItemStartedEvent, SessionRateLimitEvent, TaskEventEnvelope, TaskEventSeqEnvelope, TranslatedEvent,
	UnconfirmedUserEventEnvelope, extractContentText, AskQuestion, TypeInfoEntry;
import cydo.agent.session : AgentSession;
import cydo.agent.terminal : TerminalProcess;
import cydo.runtime.config : CydoConfig;
import cydo.domain.storage.persistence : Durability, Persistence, openDatabase;
import cydo.runtime.launch.sandbox : selectRuntimeDirBase;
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
import cydo.server.app : App, initLogger;
import cydo.server.config_resolution : loadRuntimeConfig, parseRuntimeTaskDir, prepareRuntimePools;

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

package(cydo) int checkConfigCommand(string configDir, string taskTypesPath, File output, File errors)
{
	import std.path : dirName;
	import cydo.runtime.config.yaml : ConfigFileException;

	try
	{
		auto config = loadRuntimeConfig(configDir);
		parseRuntimeTaskDir(configDir, config);
		prepareRuntimePools(configDir, config);
		auto members = (string name) => agentLeaves(config, name);
		auto catalog = new TaskTypeCatalog(configDir, dirName(taskTypesPath), taskTypesPath, members);
		catalog.reloadGlobal();
		catalog.checkAgents(members, (string name) => true);
	}
	catch (ConfigFileException e)
	{
		errors.writeln(yamlConfigDiagnostic(e));
		return 1;
	}
	output.writeln("Configuration is valid.");
	return 0;
}

/// Write a diagnostic if `errors` can take it. The exit status, which the
/// caller returns either way, must not depend on that.
private void reportError(File errors, string message)
{
	try
	{
		errors.writeln(message);
		errors.flush();
	}
	catch (Exception) {}
}

/// Run a check of command-line arguments, whose failure is a usage error.
private void checkUsage(scope void delegate() check)
{
	import std.getopt : GetOptException;

	try
		check();
	catch (Exception e)
		throw new GetOptException(e.msg);
}

/// Print the status of task `tid` once it has ended and return 0, also if it
/// failed. Every error returns 2, because WaitUntil takes 1 to mean "not yet".
version (linux)
package(cydo) int waitTaskCommand(string tid, string socket, string xdgRuntimeDir,
	File output, File errors)
{
	import std.path : buildPath;
	import cydo.mcp.wait_task : waitForTask;
	import cydo.runtime.launch.sandbox_materialization : runtimeDir;

	try
	{
		if (!socket.length)
			socket = buildPath(runtimeDir(selectRuntimeDirBase(xdgRuntimeDir)), "mcp.sock");
		auto outcome = waitForTask(tid, socket);
		if (outcome.ended)
		{
			output.writeln(outcome.text);
			output.flush();
			return 0;
		}
		reportError(errors, outcome.text);
	}
	catch (Exception e)
		reportError(errors, e.msg);
	return 2;
}

package(cydo) int showTemplateCommand(string name, File output, File errors, string configDir = null)
{
	switch (name)
	{
		case "config.yaml":
			output.write(configTemplate);
			return 0;
		case "task-types.yaml":
			output.write(taskTypesTemplate);
			return 0;
		case "AGENTS.md":
			import cydo.foundation.platform.path : bestEffortProjectPathIdentity;
			import cydo.server.config_editor : renderConfigEditorTemplate;
			try
			{
				auto root = bestEffortProjectPathIdentity(configDir is null ? resolveConfigDir() : configDir);
				output.write(renderConfigEditorTemplate(root, name));
				return 0;
			}
			catch (Exception e)
			{
				errors.writeln(yamlConfigDiagnostic(e));
				return 1;
			}
		default:
			errors.writeln("Unknown template '", name, "'. Available templates: config.yaml, task-types.yaml, AGENTS.md.");
			return 2;
	}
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

package(cydo) int runWriteShownFile(string path, string ifMatch, bool ifAbsent,
	File input, File output, File diagnostics)
{
	import core.stdc.errno : EACCES, ENOENT, EPERM, EROFS;
	import std.algorithm : canFind;
	import std.array : appender;
	import std.exception : enforce, ErrnoException;
	import std.file : FileException;
	import std.getopt : GetOptException;
	import std.path : baseName, buildPath, dirName, isAbsolute;
	import cydo.foundation.platform.directory : readFileOrDirectory;
	import cydo.foundation.platform.fs : FileKind, fileKindNoFollow, realPath,
		writeFileThroughLinksAtomically;
	import cydo.workflow.show : showMaxBytes, shownFileTag;

	enforce!GetOptException(isAbsolute(path) && !path.canFind('\0'),
		"Expected an absolute file path without NUL");
	enforce!GetOptException((ifMatch !is null) != ifAbsent,
		"Specify exactly one of --if-match and --if-absent");

	string target = path;
	try
	{
		auto bytes = appender!(ubyte[])();
		ubyte[8192] buffer;
		for (;;)
		{
			auto chunk = input.rawRead(buffer[]);
			if (!chunk.length)
				break;
			enforce(chunk.length <= showMaxBytes - bytes.data.length, "The file exceeds the shown-file size limit");
			bytes.put(chunk);
		}

		bool exists = true;
		try
			fileKindNoFollow(path);
		catch (FileException e)
		{
			if (e.errno != ENOENT)
				throw e;
			exists = false;
		}
		try
			target = exists ? realPath(path) : buildPath(realPath(dirName(path)), baseName(path));
		catch (ErrnoException e)
			throw new FileException(path, e.errno);
		if (exists)
			enforce(fileKindNoFollow(target) == FileKind.file, "Expected a regular file: " ~ target);
		if (exists == ifAbsent)
			return 2;
		if (exists && shownFileTag(readFileOrDirectory(target, showMaxBytes, 0).bytes) != '"' ~ ifMatch ~ '"')
			return 2;

		writeFileThroughLinksAtomically(target, cast(string) bytes.data, "shown");
		output.writeln(shownFileTag(bytes.data));
		return 0;
	}
	catch (Exception e)
	{
		auto filesystemError = cast(FileException) e;
		auto systemError = cast(ErrnoException) e;
		auto errorCode = filesystemError !is null ? filesystemError.errno
			: systemError !is null ? systemError.errno : 0;
		if (errorCode == EROFS || errorCode == EACCES || errorCode == EPERM)
			diagnostics.writeln(target, " is read-only in this task's sandbox. If it is managed outside CyDo (for example by home-manager), edit its source instead.");
		else
			diagnostics.writeln(e.msg);
		return 1;
	}
}

@(`CyDo backend and tooling.`)
struct Program
{
static:
	@(`Internal command that reads a shown file inside a task's sandbox.`)
	void readShownFile(Parameter!(string, "Absolute file path.") path)
	{
		import core.stdc.errno : ENOENT;
		import core.stdc.stdlib : exit;
		import std.exception : enforce, ErrnoException;
		import std.getopt : GetOptException;
		import std.path : isAbsolute;
		import std.stdio : stdout;
		import cydo.workflow.show : readShowableEntry;

		enforce!GetOptException(isAbsolute(path), "Expected an absolute file path");

		try
		{
			auto entry = readShowableEntry(path);
			stdout.writeln(entry.kind);
			stdout.rawWrite(entry.payload);
		}
		catch (Exception e)
		{
			stderr.writeln(e.msg);
			auto failure = cast(ErrnoException) e;
			exit(failure !is null && failure.errno == ENOENT ? 2 : 1);
		}
	}

	@(`Internal command that writes a shown file inside a task's sandbox.`)
	void writeShownFile(Parameter!(string, "Absolute file path.") path,
		Option!(string, "Expected current tag without quotes.") ifMatch = null,
		Option!(bool, "Require the file to be absent.") ifAbsent = false)
	{
		import core.stdc.stdlib : exit;
		import std.stdio : stdin, stdout;

		exit(runWriteShownFile(path, ifMatch, ifAbsent, stdin, stdout, stderr));
	}

	@(`Internal command that reads a Git commit inside a task's sandbox.`)
	void readGitCommit(Parameter!(string, "Commit hash.") hash,
		Parameter!(string[], "Absolute repository paths.") repositories)
	{
		import core.stdc.stdlib : exit;
		import std.stdio : stdout;
		import cydo.foundation.json : toJson;
		import cydo.workflow.git_view : readGitCommitView, sandboxGitPath, validateGitReference;

		checkUsage({ validateGitReference(hash, repositories); });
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
		import std.getopt : GetOptException;
		import std.stdio : stdout;
		import cydo.foundation.json : toJson;
		import cydo.workflow.git_view : GitCommitFileQuery, readGitFileDiff, sandboxGitPath,
			validateGitCommitFile;

		enforce!GetOptException(oldPath.length <= 1, "expected at most one old path");
		enforce!GetOptException(!oldPath.length || oldPath[0].length,
			"expected a non-empty relative git path without NUL");
		auto query = GitCommitFileQuery(repository, commit, path,
			oldMode, newMode, oldOid, newOid, oldPath.length ? oldPath[0] : null);
		checkUsage({ validateGitCommitFile(query); });
		initializeProcessSignals();
		try
			stdout.write(toJson(readGitFileDiff(sandboxGitPath(), query)));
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
			readGitSubjects, sandboxGitPath, validateGitSubjectsCommand;

		GitSubjectsCommand command;
		checkUsage({
			// Known limit: ae jsonParse gives absent fields their default values.
			command = GitSubjectsCommand(repositories, jsonParse!(GitSubjectsCommandReference[])(references));
			validateGitSubjectsCommand(command);
		});
		initializeProcessSignals();
		try
			stdout.write(toJson(readGitSubjects(sandboxGitPath(), command)));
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
			import cydo.foundation.platform.directory : validateContentReadPaths;
			import cydo.workflow.show : readContentFile;

			checkUsage({ validateContentReadPaths(root, relative); });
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

	@(`Check the server configuration and global task types. This does not run host-only probes such as the systemd agent-scope probe.`)
	void checkConfig(Option!(string, "Configuration directory.") configDir = null)
	{
		import core.stdc.stdlib : exit;
		import std.stdio : stdout;

		if (configDir is null)
			configDir = resolveConfigDir();
		auto status = checkConfigCommand(configDir, resolveTaskTypesPath(), stdout, stderr);
		if (status != 0)
			exit(status);
	}

	@(`Print a shipped configuration template.`)
	void showTemplate(
		Parameter!(string, "Template name: config.yaml, task-types.yaml, or AGENTS.md.") name,
		Option!(string, "Configuration directory for AGENTS.md overrides.") configDir = null,
	)
	{
		import core.stdc.stdlib : exit;
		import std.stdio : stdout;

		auto status = showTemplateCommand(name, stdout, stderr, configDir);
		if (status != 0)
			exit(status);
	}

	@(`Set the password for signing in to CyDo and apply it to the running server.`)
	void passwd()
	{
		import cydo.auth.credential : hashPassword, saveCredential;
		import cydo.foundation.platform.terminal : readSecretInput, readSecretLine, stdinIsTerminal;
		import cydo.web.control : CredentialReload, requestCredentialReload;
		import std.exception : enforce;
		import std.stdio : stdin, writeln;

		char[] password;
		if (stdinIsTerminal())
			readSecretInput({
				password = readSecretLine("New password: ");
				auto confirmation = readSecretLine("Confirm password: ");
				enforce(password == confirmation, "Passwords do not match.");
			});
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
		// The SChannel identity imports a machine key that only this release deletes.
		scope (exit) app.releaseTlsContext();
		auto shutdown = new ShutdownController(&app.shutdown, &app.forceKillAgents);
		// Startup resumes agents, so accept shutdown requests before it begins.
		// The event loop dispatches them once startup has finished.
		onShutdownRequested(shutdown);
		version (Windows) scope (exit)
		{
			import cydo.foundation.platform.signals : removeShutdownConsoleHandler;

			removeShutdownConsoleHandler();
		}
		app.start(databaseDurability(), noResumeTasks.value, shutdown);
		socketManager.loop();
	}

	@(`Ask the running CyDo backend to shut down and wait for it to stop.`)
	void stop(Switch!"Force-kill agents during shutdown." force)
	{
		import core.stdc.stdlib : exit;
		import cydo.web.control : requestShutdown;

		initializeProcessSignals();
		auto runtimeBase = selectRuntimeDirBase(environment.get("XDG_RUNTIME_DIR", ""));
		if (!requestShutdown(runtimeBase, force.value, { stderr.writeln("Waiting for CyDo to stop…"); }))
		{
			stderr.writeln("No CyDo backend is running.");
			exit(2);
		}
	}

	version (linux)
	{
		@(`Wait until a task has ended and print its status.`)
		void waitTask(Parameter!(string, "Task ID.") tid)
		{
			import core.stdc.stdlib : exit;
			import std.stdio : stdout;

			auto status = waitTaskCommand(tid, environment.get("CYDO_SOCKET"),
				environment.get("XDG_RUNTIME_DIR", ""), stdout, stderr);
			if (status != 0)
				exit(status);
		}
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
			Option!(int, "Set the NUL-terminated NAME=VALUE environment records read from this descriptor, then close it.", "FD") envFd = -1,
			immutable(string)[] command = null)
		{
			import cydo.runtime.launch.sandbox_init : SandboxInitOptions, runSandboxInit;

			runSandboxInit(SandboxInitOptions(execStatusFd, requireNonInitParent, keepFd,
				openFileLimit, addressSpaceLimit, cpuTimeLimit, fileSizeLimit, envFd), command);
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
			(string name) => agentLeaves(config, name));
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
			(string name) => agentLeaves(config, name));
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
		import std.exception : enforce;
		import std.getopt : GetOptException;
		import std.stdio : stderr, writeln;

		enforce!GetOptException(maxDescriptionChars <= mcpToolDescriptionMaxChars,
			format("--max-description-chars may not exceed %s", mcpToolDescriptionMaxChars));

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

	@(`Export tasks as a self-contained HTML file.`)
	void exportHtml(
		Parameter!(int[], "Task IDs to export.") tids,
		Option!(string, "Output file path (default: export.html).") output = "export.html",
		Option!(string, "Project directory (defaults to the current Git checkout root).") project = null,
	)
	{
		import std.exception : enforce;
		import std.getopt : GetOptException;

		enforce!GetOptException(tids.length > 0, "At least one task ID is required");
		initializeProcessSignals();

		import std.file : write;
		import std.format : format;
		import std.path : buildPath;

		import ae.utils.path : findProgramDirectory;

		import cydo.workflow.exporter.html : buildExportHtml, collectTaskTree, exportTaskData;
		import cydo.workflow.workspace.project_repos : ProjectRepoRegistry;
		import cydo.domain.storage.persistence : Durability, Persistence, openDatabase;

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
		auto allRows = persistence.loadTasks();
		auto taskRows = collectTaskTree(allRows, tids);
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
		TaskTable allTasks;
		foreach (ref row; allRows)
		{
			auto task = TaskData(row.tid, row.workspace, row.projectPath);
			task.agentName = row.agentName;
			task.agentSessionId = row.agentSessionId;
			task.worktreeTid = row.worktreeTid;
			allTasks[row.tid] = move(task);
		}
		auto runtimeBase = selectRuntimeDirBase(environment.get("XDG_RUNTIME_DIR", ""));
		auto projectRepos = new ProjectRepoRegistry();
		string jsonData;
		try
		{
			import std.algorithm : filter, map;
			import std.array : array;

			projectRepos.admitBeforeLoop(taskRows.filter!(row => row.agentSessionId.length > 0)
				.map!(row => row.projectPath).array);
			jsonData = exportTaskData(taskRows, config, &allTasks, runtimeBase,
				path => projectRepos.lookup(path), typeInfo);
		}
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

private enum funoptConfig = () {
	import std.getopt : config;
	FunOptConfig c;
	c.getoptConfig = [config.stopOnFirstNonOption];
	return c;
}();

private void ignoreUsage(string) {}

/// A function with the parameters of `command` which does nothing.
private template parseOnly(alias command)
{
	static if (is(typeof(command) P == __parameters))
		void parseOnly(P) {}
}

/// Whether the arguments of the command which `args` name can be parsed.
/// `funopt` reports some usage errors, such as a malformed number, with the
/// same exception types a command can throw, so parsing again tells them apart.
private bool argumentsParse(string[] args)
{
	import std.array : replace;
	import std.string : toLower;

	static void parseAction(Parameter!string action = "server",
		immutable(string)[] actionArguments = null)
	{
		foreach (name; __traits(allMembers, Program))
			if (name.toLower == action.replace("-", "").toLower)
				funopt!(parseOnly!(__traits(getMember, Program, name)), FunOptConfig.init, ignoreUsage)(
					[name] ~ actionArguments);
	}

	try
		funopt!(parseAction, funoptConfig, ignoreUsage)(args.dup);
	catch (Exception)
		return false;
	return true;
}

/// Parse and run one command line. A usage error returns 2, because commands
/// run by WaitUntil must not report one with exit status 1.
package(cydo) int runCommandLine(string[] args, File errors)
{
	import std.getopt : GetOptException;

	try
		funopt!(dispatch, funoptConfig, usageFun)(args.dup);
	catch (Exception e)
	{
		if (!cast(GetOptException) e && argumentsParse(args))
			throw e;
		reportError(errors, e.msg);
		return 2;
	}
	return 0;
}

void run(string[] args)
{
	import configy.exceptions : ConfigException;
	import core.stdc.stdlib : exit;
	import cydo.runtime.launch.sandbox_materialization : RuntimeDirectoryError;
	import cydo.runtime.launch.control_directory : ControlError;
	import dyaml.exception : MarkedYAMLException;

	try
	{
		const status = runCommandLine(args, stderr);
		if (status != 0)
			exit(status);
	}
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
