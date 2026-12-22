module cydo.cli.config_commands_test;

version (unittest):

import cydo.cli.initialize : configTemplate, taskTypesTemplate;
import cydo.cli.program : checkConfigCommand, showTemplateCommand;
import cydo.domain.task_types.definition : packagedTaskTypesPath;
import cydo.foundation.testing : ScopedEnv, TestDir;
import std.algorithm : canFind;
import std.range : empty;
import std.file : read, write;
import std.path : buildPath;
import std.stdio : File;

private struct CommandResult
{
	int status;
	string output;
	string errors;

	void assertSuccess(string expectedOutput) const
	{
		assert(status == 0, errors);
		assert(errors.empty, errors);
		assert(output == expectedOutput, output);
	}

	void assertFailure(string[] diagnosticParts...) const
	{
		assert(status == 1, errors);
		assert(output.empty, output);
		foreach (part; diagnosticParts)
			assert(errors.canFind(part), errors);
	}
}

private CommandResult captureCommand(string dir, scope int delegate(File, File) command)
{
	auto outputPath = buildPath(dir, "stdout");
	auto errorsPath = buildPath(dir, "stderr");
	File output = File(outputPath, "wb");
	File errors = File(errorsPath, "wb");
	auto status = command(output, errors);
	output.close();
	errors.close();
	return CommandResult(status, cast(string) read(outputPath), cast(string) read(errorsPath));
}

private CommandResult checkConfig(string dir)
{
	return captureCommand(dir, (output, errors) =>
		checkConfigCommand(dir, packagedTaskTypesPath(), output, errors));
}

private string workspaceConfig(string root)
{
	return "workspaces:\n  local:\n    root: '" ~ root ~ "'\ndefault_agent: codex\n";
}

@("check-config accepts a valid config and task type overlay")
unittest
{
	auto scratch = TestDir("check-config");
	write(buildPath(scratch.path, "config.yaml"), workspaceConfig(scratch.path));
	write(buildPath(scratch.path, "task-types.yaml"), "task_types: {sample: {agent: codex}}\n");

	checkConfig(scratch.path).assertSuccess("Configuration is valid.\n");
}

@("check-config succeeds with defaults when config.yaml is absent")
unittest
{
	auto scratch = TestDir("check-config");
	auto home = ScopedEnv(["HOME": scratch.sub("home")]);

	checkConfig(scratch.path).assertSuccess("Configuration is valid.\n");
}

@("check-config reports the file and location of malformed YAML")
unittest
{
	auto scratch = TestDir("check-config");
	auto path = buildPath(scratch.path, "config.yaml");
	// The YAML parser identifies the malformed value by its position.
	write(path, "workspaces: [}\n");

	checkConfig(scratch.path).assertFailure(path, "syntax error", path ~ ":1,14");
}

@("check-config reports the unknown configuration key")
unittest
{
	auto scratch = TestDir("check-config");
	auto path = buildPath(scratch.path, "config.yaml");
	write(path, workspaceConfig(scratch.path) ~ "unknown_config_key: true\n");

	checkConfig(scratch.path).assertFailure(path, "unknown_config_key");
}

@("check-config reports an unknown default_agent")
unittest
{
	auto scratch = TestDir("check-config");
	auto path = buildPath(scratch.path, "config.yaml");
	write(path, "workspaces:\n  local:\n    root: '" ~ scratch.path ~ "'\n"
		~ "default_agent: missing-agent\n");

	checkConfig(scratch.path).assertFailure(path, "default_agent", "missing-agent");
}

@("check-config reports a task type that names an unknown agent")
unittest
{
	auto scratch = TestDir("check-config");
	auto path = buildPath(scratch.path, "task-types.yaml");
	write(buildPath(scratch.path, "config.yaml"), workspaceConfig(scratch.path));
	write(path, "task_types: {sample: {agent: missing-agent}}\n");

	checkConfig(scratch.path).assertFailure(path, "sample: agent", "missing-agent");
}

@("check-config rejects a malformed task directory template")
unittest
{
	auto scratch = TestDir("check-config");
	auto path = buildPath(scratch.path, "config.yaml");
	write(path, workspaceConfig(scratch.path) ~ "task_dir: '{{ broken'\n");

	checkConfig(scratch.path).assertFailure(path, "task_dir");
}

@("check-config rejects an invalid score pool formula")
unittest
{
	auto scratch = TestDir("check-config");
	auto path = buildPath(scratch.path, "config.yaml");
	write(path, workspaceConfig(scratch.path) ~ q"YAML
agents:
  codex: {driver: codex}
  scored:
    pool: {members: [codex], strategy: score, score_formula: '{{ missing_variable }}'}
YAML");

	checkConfig(scratch.path).assertFailure(path, "agents[scored].pool.score_formula", "missing_variable");
}

@("show-template writes the embedded templates byte for byte")
unittest
{
	auto scratch = TestDir("show-template");
	foreach (name, expected; ["config.yaml": configTemplate, "task-types.yaml": taskTypesTemplate])
		captureCommand(scratch.path, (output, errors) => showTemplateCommand(name, output, errors))
			.assertSuccess(expected);
}

@("show-template lists valid names when the requested template is unknown")
unittest
{
	auto scratch = TestDir("show-template");
	captureCommand(scratch.path, (output, errors) => showTemplateCommand("missing.yaml", output, errors))
		.assertFailure("missing.yaml", "config.yaml", "task-types.yaml");
}

version (Posix)
@("show-template uses an explicit config directory and matches a synced override")
unittest
{
	import cydo.domain.task_types.definition : packagedTaskTypesPath;
	import cydo.foundation.platform.fs : realPath, symlink;
	import cydo.foundation.testing : externalTestsEnabled, requiredPin;
	import cydo.runtime.config : configPath;
	import cydo.runtime.config.paths : resolveConfigDir;
	import cydo.server.config_editor : syncConfigEditor;
	import cydo.server.config_resolution : loadRuntimeConfig;
	import cydo.server.notices : NoticeBoard, NoticeBoardHost;
	import std.file : mkdirRecurse;
	import std.path : dirName;
	import std.process : Config, execute;

	if (!externalTestsEnabled("show-template uses an explicit config directory and matches a synced override"))
		return;
	auto scratch = TestDir("show-config-editor-template");
	auto home = ScopedEnv(["HOME": scratch.sub("home")]);
	auto configDir = realPath(scratch.sub("config"));
	auto aliasDir = resolveConfigDir();
	mkdirRecurse(dirName(aliasDir));
	symlink(configDir, aliasDir);
	auto overridePath = buildPath(configDir, "defs", "config_editor", "AGENTS.md");
	mkdirRecurse(dirName(overridePath));
	write(overridePath, "Local instructions for {{ config_dir }}\n");
	write(configPath(aliasDir), "workspaces: {}\nui: {config_editor: true}\n");
	auto config = loadRuntimeConfig(aliasDir);
	auto notices = new NoticeBoard(NoticeBoardHost((string) {}));
	syncConfigEditor(config, notices);

	auto expected = cast(string) read(buildPath(configDir, "AGENTS.md"));
	assert(expected == "Local instructions for " ~ configDir ~ "\n");
	// A configure sandbox sees the physical directory even when the HOME alias is absent.
	auto sandboxHome = ScopedEnv(["HOME": scratch.sub("sandbox-home")]);
	auto result = execute([requiredPin("CYDO_TEST_CYDO_BIN"), "show-template", "AGENTS.md",
		"--config-dir", configDir], null, Config.none, size_t.max, dirName(dirName(packagedTaskTypesPath())));
	assert(result.status == 0 && result.output == expected, result.output);
}
