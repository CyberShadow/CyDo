module cydo.server.config_editor;

import std.algorithm : find;
import std.array : join;
import std.exception : enforce;
import std.file : thisExePath;
import std.path : buildPath;
import std.typecons : Nullable;

import ae.utils.path : findProgramDirectory;
import cydo.domain.task_types.catalog : discoverTaskTypeLayers;
import cydo.domain.task_types.definition : promptTemplateSource, substituteVars;
import cydo.foundation.platform.fs : readRegularFile, writeFileThroughLinksAtomically;
import cydo.foundation.version_info : cydoVersion;
import cydo.protocol : Notice, NoticeLevel;
import cydo.runtime.config : CydoConfig, configWorkspaceName;
import cydo.server.notices : NoticeBoard;

package(cydo):

string renderConfigEditorTemplate(string configDir, string name)
{
	auto base = findProgramDirectory("defs/task-types.yaml");
	enforce(base !is null, "Could not locate shipped CyDo definitions");
	auto defs = buildPath(base, "defs");
	auto layers = discoverTaskTypeLayers(configDir, defs, buildPath(defs, "task-types.yaml"), "");
	auto path = buildPath("config_editor", name);
	auto source = promptTemplateSource(layers.promptDirs, path);
	enforce(source !is null, "Could not locate template " ~ path);
	return substituteVars(source, [
		"version": cydoVersion(),
		"executable": thisExePath(),
		"defs_dir": defs,
		"config_dir": configDir,
		"repository_url": "https://github.com/CyberShadow/CyDo",
	]);
}

void syncConfigEditor(const ref CydoConfig config, NoticeBoard notices)
{
	enum noticeId = "config_editor";
	string[] failures;
	if (config.ui.config_editor)
	{
		auto workspace = config.workspaces.find!(candidate => candidate.name == configWorkspaceName);
		auto root = workspace[0].root;
		foreach (name; ["AGENTS.md", "CLAUDE.md"])
		{
			try
			{
				auto expected = renderConfigEditorTemplate(root, name);
				auto path = buildPath(root, name);
				string current;
				if (!readRegularFile(path, current, detail => new Exception(path ~ ": " ~ detail))
					|| current != expected)
					writeFileThroughLinksAtomically(path, expected, "agent instructions");
			}
			catch (Exception e)
			{
				failures ~= "CyDo could not write " ~ name ~ " in " ~ root ~ ": " ~ e.msg;
			}
		}
	}
	notices.set(noticeId, failures.length == 0 ? Nullable!Notice.init : Nullable!Notice(Notice(
		level: NoticeLevel.warning,
		description: failures.join("\n"),
		impact: "Run cydo show-template AGENTS.md to read the instructions.",
	)));
}
