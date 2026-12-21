module cydo.workflow.history.file_load;

import core.time : Duration, MonoTime;
import std.algorithm : min;
import std.file : FileException, read;
import std.typecons : Nullable;

import cydo.agent.contract : Agent, HistoryAccess, HistoryTarget, PersistedHistoryBoundary, ResourceDiscovery;
import cydo.agent.drivers.claude : ClaudeCodeAgent;
import cydo.agent.drivers.claude_branches : ClaudeRewindMarker, claudeRewindMarkers;
import cydo.agent.drivers.claude_queue : ClaudeHistoryError;
import cydo.domain.tasks.model : ResourceHistoryReplay;
import cydo.foundation.platform.fs : exists = pathExists, getSize = pathSize, isMissingPathError;
import cydo.foundation.text.jsonl : completeJsonlPrefix;
import cydo.protocol : TaskResourceKind;
import cydo.runtime.config : AgentDriver;
import cydo.workflow.history.jsonl_store : StagedHistory;

package(cydo):

struct FileHistoryJob
{
	Agent agent;
	HistoryAccess owner;
	string path;
	HistoryTarget target;
	ulong maxBytes;
	Nullable!ulong byteLimit;
	bool discover;
	bool resource;
	bool rethrowHistoryErrors;
	int tid;
	string agentName;
}

final class FileHistoryRead
{
	Duration elapsed;
	string content;
	string claudeVerdictContent;
	size_t claudeObservedBytes;
	bool readClaudeFile;
	ClaudeRewindMarker[] markers;
	ResourceDiscovery[] discoveries;
	bool discovered;
	bool missing;
	string historyLoadError;
	StagedHistory staged;
	Nullable!PersistedHistoryBoundary[] persistedBoundaries;
	size_t[] enqueueIndices;
	ClaudeCodeAgent.HistoryPromptUuids claudePromptUuids;
	string[] ambiguousClaudePrompts;
	bool hasQueueOps;
	int userMsgFromJsonl;
	bool[int] ineligible;
	int[int] firstByLastLine;
	bool lastUserAnchorAmbiguous;
	ResourceHistoryReplay replay;
}

FileHistoryRead runFileHistoryJob(FileHistoryJob job)
{
	auto start = MonoTime.currTime;
	auto result = new FileHistoryRead;
	scope(exit) result.elapsed = MonoTime.currTime - start;
	if (job.resource)
	{
		try
		{
			auto bytes = getSize(job.path);
			if (!job.byteLimit.isNull)
				bytes = min(bytes, job.byteLimit.get);
			result.content = completeJsonlPrefix(cast(string) read(job.path, cast(size_t) bytes));
		}
		catch (FileException error)
		{
			if (!isMissingPathError(error.errno))
				throw error;
			result.missing = true;
			return result;
		}
	}
	else
	{
		auto bytes = job.byteLimit.isNull ? job.maxBytes : min(job.maxBytes, job.byteLimit.get);
		if (job.path.length > 0 && bytes > 0 && exists(job.path))
		{
			if (job.agent.driver == AgentDriver.claude && job.byteLimit.isNull)
			{
				auto physicalContent = cast(string) read(job.path);
				result.claudeObservedBytes = physicalContent.length;
				result.claudeVerdictContent = completeJsonlPrefix(physicalContent);
				result.readClaudeFile = true;
				result.content = completeJsonlPrefix(
					result.claudeVerdictContent[0 .. min(bytes, result.claudeVerdictContent.length)]);
			}
			else
				result.content = completeJsonlPrefix(cast(string) read(job.path, cast(size_t) bytes));
		}
	}
	scanFileHistory(job, result);
	return result;
}

FileHistoryRead runFileHistoryJob(FileHistoryJob job, string content)
{
	auto start = MonoTime.currTime;
	auto result = new FileHistoryRead;
	scope(exit) result.elapsed = MonoTime.currTime - start;
	result.content = content;
	scanFileHistory(job, result);
	return result;
}

private void scanFileHistory(FileHistoryJob job, FileHistoryRead result)
{
	try
	{
		if (job.agent.driver == AgentDriver.claude && job.target.kind != TaskResourceKind.claude_subagent)
			result.markers = claudeRewindMarkers(result.content, job.path);
		if (job.discover)
		{
			auto claude = cast(ClaudeCodeAgent) job.agent;
			result.discoveries = claude is null ? job.agent.discoverResources(job.owner, result.content)
				: claude.discoverResourcesFromMarkers(job.owner, result.markers);
			result.discovered = true;
		}
	}
	catch (ClaudeHistoryError error)
	{
		if (job.rethrowHistoryErrors)
			throw error;
		result.historyLoadError = error.msg;
	}
}

version (unittest)
{
	import cydo.agent.drivers.pi : PiAgent;
	import cydo.foundation.testing : TestDir;
	import std.file : mkdir, write;
	import std.path : buildPath;
}

@("File history uses the smaller of the byte limit and the watermark")
unittest
{
	auto scratch = TestDir("file-history");
	auto path = buildPath(scratch.path, "pi.jsonl");
	enum first = `{"type":"session","version":3,"id":"pi"}` ~ "\n";
	enum second = `{"type":"session_info","name":"example"}` ~ "\n";
	write(path, first ~ second);

	FileHistoryJob job;
	job.agent = new PiAgent;
	job.path = path;
	job.maxBytes = first.length + second.length;
	job.byteLimit = first.length + 1;
	assert(runFileHistoryJob(job).content == first);

	job.maxBytes = first.length + 1;
	job.byteLimit = first.length + second.length;
	assert(runFileHistoryJob(job).content == first);
}

@("Claude file history observes beyond the watermark and excludes a partial trailing row")
unittest
{
	auto scratch = TestDir("file-history");
	auto path = buildPath(scratch.path, "claude.jsonl");
	enum first = `{"type":"user","uuid":"first","parentUuid":null}` ~ "\n";
	enum second = `{"type":"assistant","uuid":"second","parentUuid":"first"}` ~ "\n";
	enum physical = first ~ second ~ `{"type":"user"`;
	write(path, physical);

	FileHistoryJob job;
	job.agent = new ClaudeCodeAgent;
	job.path = path;
	job.maxBytes = first.length + 1;
	auto result = runFileHistoryJob(job);
	assert(result.readClaudeFile);
	assert(result.claudeObservedBytes == physical.length);
	assert(result.claudeVerdictContent == first ~ second);
	assert(result.content == first);
}

@("A Claude rewind grammar error stops discovery and can be rethrown for snapshots")
unittest
{
	import std.exception : assertThrown;
	import std.string : indexOf;
	import cydo.runtime.launch.types : NativeHistoryProfile;

	auto scratch = TestDir("file-history");
	auto path = buildPath(scratch.path, "claude.jsonl");
	enum malformed = `{"type":"last-prompt","rewound":true,"cutUuid":"cut"}` ~ "\n";
	write(path, malformed);

	FileHistoryJob job;
	job.agent = new ClaudeCodeAgent;
	job.path = path;
	job.owner = HistoryAccess(job.agent, NativeHistoryProfile.init, "claude", path);
	job.maxBytes = malformed.length;
	job.discover = true;
	auto result = runFileHistoryJob(job);
	assert(result.historyLoadError.indexOf("missing required field [line 1, field leafUuid]") >= 0);
	assert(!result.discovered);
	assert(result.discoveries.length == 0);

	// The snapshot scans the supplied bytes even if the on-disk history is valid.
	write(path, `{"type":"user","uuid":"first","parentUuid":null}` ~ "\n");
	job.rethrowHistoryErrors = true;
	assertThrown!ClaudeHistoryError(runFileHistoryJob(job, malformed));
}

@("Virtual file history reports an absent transcript as missing")
unittest
{
	auto scratch = TestDir("file-history");
	FileHistoryJob job;
	job.agent = new ClaudeCodeAgent;
	job.path = buildPath(scratch.path, "missing.jsonl");
	job.target = HistoryTarget(TaskResourceKind.claude_subagent, "missing");
	job.resource = true;
	assert(runFileHistoryJob(job).missing);
}

@("Virtual file history propagates an error reading a directory")
unittest
{
	import std.exception : assertThrown;

	auto scratch = TestDir("file-history");
	auto path = buildPath(scratch.path, "agent-child.jsonl");
	mkdir(path);

	FileHistoryJob job;
	job.agent = new ClaudeCodeAgent;
	job.path = path;
	job.target = HistoryTarget(TaskResourceKind.claude_subagent, "child");
	job.resource = true;
	assertThrown!FileException(runFileHistoryJob(job));
}

@("Claude subagent file history skips rewind markers")
unittest
{
	import std.array : join;
	import cydo.agent.drivers.claude_branches : attachmentRewindRows;

	auto scratch = TestDir("file-history");
	auto path = buildPath(scratch.path, "agent-child.jsonl");
	auto content = attachmentRewindRows.join("\n") ~ "\n";
	write(path, content);

	FileHistoryJob job;
	job.agent = new ClaudeCodeAgent;
	job.path = path;
	job.resource = true;
	job.target = HistoryTarget(TaskResourceKind.claude_pre_undo, "u2");
	auto preUndo = runFileHistoryJob(job);
	assert(preUndo.markers.length == 1);
	assert(preUndo.markers[0].cutUuid == "u2");

	job.target = HistoryTarget(TaskResourceKind.claude_subagent, "child");
	auto subagent = runFileHistoryJob(job);
	assert(subagent.content == content);
	assert(subagent.markers.length == 0);
}
