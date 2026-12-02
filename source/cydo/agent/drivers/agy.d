module cydo.agent.drivers.agy;

import core.time : Duration, msecs, seconds;
import etc.c.sqlite3;

import std.algorithm : canFind, countUntil, endsWith, max, min, startsWith;
import std.array : appender, join, replace, split;
import std.base64 : Base64;
import std.conv : to;
import std.exception : enforce;
import std.file : copy, DirEntry, dirEntries, exists, getSize, isDir, isFile,
	isSymlink, mkdirRecurse, read, readText, remove, rename, rmdir, rmdirRecurse,
	SpanMode, symlink, timeLastModified, write;
import std.format : format;
import std.json : JSONType, JSONValue, parseJSON;
import std.logger : errorf, tracef, warningf;
import std.path : baseName, buildPath, dirName, expandTilde, extension;
import std.process : environment;
import std.stdio : File;
import std.string : indexOf, lastIndexOf, lineSplitter, strip, stripLeft,
	stripRight, toLower, toStringz;
import std.typecons : Nullable;
import std.uuid : randomUUID;

import ae.utils.array : nonNull;
import ae.utils.json : JSONExtras, JSONFragment, JSONName, JSONOptional,
	JSONPartial, jsonParse, toJson;
import ae.utils.promise : Promise, reject, resolve;
import ae.sys.timing : setTimeout, TimerTask;
import ae.utils.time.types : AbsTime;

import cydo.agent.contract : Agent, CompanionHistoryAgent, DiscoveredSession,
	HistoryReplay, InterruptedToolCallRepair, PersistedHistoryBoundary,
	PersistedHistoryBoundaryKind, RewindResult, SessionConfig, SessionMeta;
import cydo.agent.drivers.agy_store : agyStoreDbPath, AgyStoreException, editAgyUserInput,
	editTranscriptStep, forkAgyStore, readAgyStoreLastModel, readAgyStoreStepModels,
	rebuildTranscriptChunks, requireConversationId, transcriptMaxStep, transcriptPrefix,
	truncateAgyStore, writeAgyTranscript;
import cydo.agent.process : AgentProcess, ExecFailure, FramingMode, ProcessEnding,
	SandboxInitLaunch;
import cydo.agent.session : AgentSession, AgentSubmissionReceipt, BackgroundWork,
	betweenTurnsRejection, EndingCause, EndMode, MessageSource, ModelChange,
	SessionEnding, SubmissionHistoryCancelled;
import cydo.foundation.text.title : truncateTitle;
import cydo.protocol;
import cydo.runtime.config : AgentDriver, ModelSpec, ModelSpecFields;
import cydo.runtime.launch.sandbox : buildCommandPrefix, cleanup, cydoBinaryDir,
	cydoBinaryPath, effectiveEnvValue, executableMountPaths, resolveExecutablePath;
import cydo.runtime.launch.sandbox_paths : PathAccess, SandboxPathOrigin,
	SandboxPathOriginKind, SandboxPaths;
import cydo.runtime.launch.types : NativeHistoryProfile, NativeHistoryRule,
	ProcessLaunch;

// agy truncates individual rule files at 24000 bytes; 20000 leaves headroom
private enum size_t agyRuleChunkMaxBytes = 20_000;

// parseIso8601Timestamp requires 3-digit milliseconds and +/-HH:MM while agy emits Go RFC3339Nano
AbsTime parseAgyTimestamp(string s) nothrow
{
	if (s.length == 0)
		return AbsTime.init;
	try
	{
		if (s[$ - 1] == 'Z' || s[$ - 1] == 'z')
			s = s[0 .. $ - 1] ~ "+00:00";
		auto tIdx = s.indexOf('T');
		if (tIdx < 0)
			return parseIso8601Timestamp(s);
		auto dotIdx = s.indexOf('.', tIdx);
		if (dotIdx < 0)
			return parseIso8601Timestamp(s);
		size_t tzIdx = dotIdx + 1;
		while (tzIdx < s.length && s[tzIdx] >= '0' && s[tzIdx] <= '9')
			tzIdx++;
		auto frac = s[dotIdx + 1 .. tzIdx];
		string ms;
		if (frac.length == 0)
			ms = "000";
		else if (frac.length == 1)
			ms = frac ~ "00";
		else if (frac.length == 2)
			ms = frac ~ "0";
		else
			ms = frac[0 .. 3];
		auto normalized = s[0 .. dotIdx + 1] ~ ms ~ s[tzIdx .. $];
		return parseIso8601Timestamp(normalized);
	}
	catch (Exception)
		return AbsTime.init;
}

// agy writes tool arguments under "args" in transcript*.jsonl and under "parameters"
// in live stream-json tool_info payloads; compact transcript.jsonl also stringifies values
private JSONFragment extractAgyToolArgsFragment(JSONValue container)
{
	if (container.type != JSONType.object)
		return JSONFragment("{}");

	foreach (key; ["args", "parameters", "arguments"])
	{
		if (key !in container.object)
			continue;
		auto val = container.object[key];
		if (val.type == JSONType.object)
		{
			JSONValue normalized = parseJSON(`{}`);
			foreach (k, v; val.object)
			{
				if (v.type == JSONType.string && v.str.length >= 2)
				{
					auto s = v.str;
					if ((s[0] == '"' && s[$ - 1] == '"')
						|| (s[0] == '{' && s[$ - 1] == '}')
						|| (s[0] == '[' && s[$ - 1] == ']'))
					{
						try
						{
							normalized.object[k] = parseJSON(s);
							continue;
						}
						catch (Exception) {}
					}
				}
				normalized.object[k] = v;
			}
			return JSONFragment(normalized.toString());
		}
		if (val.type == JSONType.array)
			return JSONFragment(val.toString());
		if (val.type == JSONType.string)
		{
			try
			{
				auto parsed = parseJSON(val.str);
				return JSONFragment(parsed.toString());
			}
			catch (Exception)
				return JSONFragment(toJson(["raw": val.str]));
		}
	}
	return JSONFragment("{}");
}

// agy formats mcp tool names with single underscores (`mcp_<server>_<tool>`)
void decomposeAgyToolName(string rawName, ref string name,
	ref string toolServer, ref string toolSource)
{
	if (rawName.startsWith("mcp__"))
	{
		decomposeToolName(rawName, name, toolServer, toolSource);
		return;
	}
	if (rawName.startsWith("mcp_"))
	{
		auto rest = rawName[4 .. $];
		auto sep = rest.indexOf('_');
		if (sep > 0 && sep + 1 < cast(ptrdiff_t) rest.length)
		{
			toolServer = rest[0 .. sep];
			name = rest[sep + 1 .. $];
			toolSource = "mcp";
			return;
		}
	}
	name = rawName;
}

// agy 1.4.11 lazy-loads every MCP tool behind `call_mcp_tool` with
// {ServerName, ToolName, Arguments}; this finds the MCP tool such a call
// invokes so it can be reported like the other drivers report MCP calls, which
// gives cydo's own tools (AskUserQuestion, Task, ...) their dedicated handling
bool agyMcpCallTarget(string rawName, JSONFragment input, out string server,
	out string tool, out JSONFragment arguments)
{
	if (rawName != "call_mcp_tool" || input.json.length == 0)
		return false;
	JSONValue args;
	try
		args = parseJSON(input.json);
	catch (Exception)
		return false;
	if (args.type != JSONType.object)
		return false;
	auto serverVal = "ServerName" in args.object;
	auto toolVal = "ToolName" in args.object;
	if (serverVal is null || toolVal is null || serverVal.type != JSONType.string
		|| toolVal.type != JSONType.string || serverVal.str.length == 0 || toolVal.str.length == 0)
		return false;

	string argumentsJson = "{}";
	if (auto inner = "Arguments" in args.object)
	{
		if (inner.type == JSONType.object)
			argumentsJson = inner.toString();
		else if (inner.type == JSONType.string)
		{
			try
			{
				auto parsed = parseJSON(inner.str);
				if (parsed.type == JSONType.object)
					argumentsJson = parsed.toString();
			}
			catch (Exception) {}
		}
	}
	server = serverVal.str;
	tool = toolVal.str;
	arguments = JSONFragment(argumentsJson);
	return true;
}

bool parseAgyStepAnchor(string anchor, out int stepIndex) pure @safe nothrow
{
	stepIndex = -1;
	if (!anchor.startsWith("step:"))
		return false;
	auto numStr = anchor["step:".length .. $];
	if (numStr.length == 0)
		return false;
	try
	{
		stepIndex = numStr.to!int;
		return stepIndex >= 0;
	}
	catch (Exception)
		return false;
}

bool isAgyContextSummaryContent(string content) pure @safe
{
	return content.canFind("<CONTEXT_SUMMARY>") && !content.canFind("<USER_REQUEST>");
}

// mid-turn PreInvocation hook injections record USER_INPUT under SYSTEM_SDK wrapped in <USER_REQUEST>
bool isCanonicalAgyUserInput(string src, string content) pure @safe
{
	if (isAgyContextSummaryContent(content))
		return false;
	if (src == "USER_EXPLICIT")
		return true;
	if (src == "SYSTEM_SDK" && content.canFind("<USER_REQUEST>"))
		return true;
	return false;
}

private bool isTurnClosingAgyPlannerResponse(JSONValue j) pure
{
	if (j.type != JSONType.object)
		return false;
	bool hasTools = ("tool_calls" in j.object
		&& j.object["tool_calls"].type == JSONType.array
		&& j.object["tool_calls"].array.length > 0);
	if (hasTools)
		return false;
	bool hasThinking = ("thinking" in j.object
		&& j.object["thinking"].type == JSONType.string
		&& j.object["thinking"].str.length > 0);
	bool hasContent = ("content" in j.object
		&& j.object["content"].type == JSONType.string
		&& j.object["content"].str.length > 0);
	return hasThinking || hasContent;
}

// resolve shorthand names and normalize bare family slugs to explicit effort ids
// matching `agy models` output (for example `gemini-4-argon` -> `gemini-4-argon-medium`)
string canonicalAgyModelId(string rawModel, string rawEffort = "") pure @safe
{
	auto trimmed = rawModel.strip();
	if (trimmed.length == 0)
		return "";

	string model;
	switch (trimmed.toLower())
	{
		case "argon":  model = "gemini-4-argon"; break;
		case "best":   model = "gemini-4-argon-high"; break;
		case "flash":  model = "gemini-3.8-flash"; break;
		case "opus":   model = "claude-opus-5-5"; break;
		case "sonnet": model = "claude-sonnet-5-5"; break;
		default:       model = trimmed.toLower(); break;
	}

	string bakedEffort;
	foreach (suffix; ["-xhigh", "-high", "-medium", "-low", "-max"])
	{
		if (model.length > suffix.length && model.endsWith(suffix))
		{
			bakedEffort = suffix[1 .. $];
			model = model[0 .. $ - suffix.length];
			break;
		}
	}

	string effort = rawEffort.strip().toLower();
	if (effort.length == 0)
		effort = bakedEffort.length > 0 ? bakedEffort : "medium";
	if (effort == "xhigh" || effort == "max")
		effort = "high";
	if (model.startsWith("gpt-oss-120b"))
		effort = "medium";

	return model ~ "-" ~ effort;
}

// map agy's human-readable `<USER_SETTINGS_CHANGE>` display names (such as
// "Claude Opus 5.5 (High)" or "Gemini 3.8 Flash (Low)") to CLI model ids
/// Whether a model draws on agy's "Claude and GPT models" quota rather than the
/// Gemini one, the two groups `agy -p /usage` reports (as of agy 1.4.10).
bool agyModelUsesThirdPartyQuota(string model) pure @safe
{
	auto canonical = canonicalAgyModelId(model, "");
	return canonical.startsWith("claude-") || canonical.startsWith("gpt-");
}

/// Usage keys under which the two agy quota groups are published, beside each
/// agy agent's own key, so a task can show the group of the model it runs.
enum agyGeminiQuotaKey = "agy-quota-gemini";
enum agyThirdPartyQuotaKey = "agy-quota-third-party";

string agyDisplayModelToSlug(string display) pure @safe
{
	auto s = display.strip();
	if (s.length == 0 || s.toLower() == "none")
		return "";
	if (!s.canFind(' '))
		return canonicalAgyModelId(s, "");

	string effort;
	if (s[$ - 1] == ')')
	{
		auto openParen = s.lastIndexOf('(');
		if (openParen > 0)
		{
			effort = s[openParen + 1 .. $ - 1].strip().toLower();
			s = s[0 .. openParen].strip();
		}
	}

	auto lower = s.toLower();
	string base;
	switch (lower)
	{
		case "gemini 4 argon":   base = "gemini-4-argon"; break;
		case "gemini 3.8 flash": base = "gemini-3.8-flash"; break;
		case "claude opus 5.5":  base = "claude-opus-5-5"; break;
		case "claude sonnet 5.5": base = "claude-sonnet-5-5"; break;
		case "gpt-oss 120b":     base = "gpt-oss-120b"; break;
		default:
			bool hyphenateDots = lower.startsWith("claude ");
			char[] slugBuf;
			foreach (ch; lower)
			{
				if (ch == ' ')
				{
					if (slugBuf.length > 0 && slugBuf[$ - 1] != '-')
						slugBuf ~= '-';
				}
				else if (ch == '.' && hyphenateDots)
					slugBuf ~= '-';
				else
					slugBuf ~= ch;
			}
			base = cast(string) slugBuf.idup;
			break;
	}
	return canonicalAgyModelId(base, effort);
}

// extract the newly selected model from a USER_INPUT `<USER_SETTINGS_CHANGE>` block
string parseAgyModelSettingChange(string content) pure @safe
{
	enum openTag = "<USER_SETTINGS_CHANGE>";
	enum closeTag = "</USER_SETTINGS_CHANGE>";
	auto start = content.lastIndexOf(openTag);
	if (start < 0)
		return "";
	auto bodyStart = start + openTag.length;
	auto end = content.indexOf(closeTag, bodyStart);
	auto block = end >= 0 ? content[bodyStart .. end] : content[bodyStart .. $];

	enum marker = "changed setting `Model Selection` from ";
	auto mPos = block.lastIndexOf(marker);
	if (mPos < 0)
		return "";
	auto afterFrom = block[mPos + marker.length .. $];
	enum toSep = " to ";
	auto toPos = afterFrom.indexOf(toSep);
	if (toPos < 0)
		return "";
	auto rest = afterFrom[toPos + toSep.length .. $];

	ptrdiff_t endPos = cast(ptrdiff_t) rest.length;
	foreach (sep; [". ", ".\n", ".\r", "\n", "\r"])
	{
		auto p = rest.indexOf(sep);
		if (p >= 0 && p < endPos)
			endPos = p;
	}
	auto selected = rest[0 .. endPos].strip().stripRight(".");
	return agyDisplayModelToSlug(selected);
}

// extract `<agyRoot>` and `<sessionId>` from `<agyRoot>/brain/<sessionId>/.system_generated/logs/transcript*.jsonl`
private bool parseAgyTranscriptLocator(string historyPath, out string agyRoot, out string sessionId) pure @safe
{
	if (historyPath.length == 0)
		return false;
	auto logsDir = dirName(historyPath);
	if (baseName(logsDir) != "logs")
		return false;
	auto sysDir = dirName(logsDir);
	if (baseName(sysDir) != ".system_generated")
		return false;
	auto convDir = dirName(sysDir);
	auto brainDir = dirName(convDir);
	if (baseName(brainDir) != "brain")
		return false;
	sessionId = baseName(convDir);
	agyRoot = dirName(brainDir);
	return sessionId.length > 0 && agyRoot.length > 0;
}

// read the model last used in a persisted agy conversation from its sqlite store
// and any newer `<USER_SETTINGS_CHANGE>` recorded in its transcript
private struct PersistedModelCacheEntry
{
	string stamp;
	string model;
}

// readPersistedAgyModel runs on every send to an agy task (the usage-fallback respawn
// check) and reads the whole transcript; the answer only changes when one of the files it
// reads does, so it is cached by their sizes and modification times
private PersistedModelCacheEntry[string] persistedModelCache;

private string persistedModelStamp(string profileRoot, string sessionId) nothrow
{
	try
	{
		string stamp;
		auto dbPath = AgyAgent.conversationDbPath(profileRoot, sessionId);
		foreach (path; [dbPath, dbPath ~ "-wal", AgyAgent.transcriptFullPath(profileRoot, sessionId),
			AgyAgent.transcriptCompactPath(profileRoot, sessionId)])
			stamp ~= exists(path)
				? format!"%d:%d;"(getSize(path), timeLastModified(path).stdTime) : "-;";
		return stamp;
	}
	catch (Exception)
		return null; // unreadable now: no stamp, so nothing is cached
}

string readPersistedAgyModel(string profileRoot, string sessionId) nothrow
{
	if (profileRoot.length == 0 || sessionId.length == 0)
		return "";
	auto cacheKey = profileRoot ~ "\0" ~ sessionId;
	auto stamp = persistedModelStamp(profileRoot, sessionId);
	if (stamp !is null)
		if (auto cached = cacheKey in persistedModelCache)
			if (cached.stamp == stamp)
				return cached.model;
	auto model = readPersistedAgyModelUncached(profileRoot, sessionId);
	if (stamp !is null)
	{
		try
			persistedModelCache[cacheKey] = PersistedModelCacheEntry(stamp, model);
		catch (Exception) {}
	}
	return model;
}

private string readPersistedAgyModelUncached(string profileRoot, string sessionId) nothrow
{

	int dbStep = -1;
	auto dbModel = readAgyStoreLastModel(buildPath(profileRoot, "antigravity-cli"), sessionId, dbStep);

	int transcriptStep = -1;
	string transcriptModel;
	try
	{
		auto tPath = AgyAgent.transcriptFullPath(profileRoot, sessionId);
		if (!exists(tPath))
			tPath = AgyAgent.transcriptCompactPath(profileRoot, sessionId);
		if (exists(tPath) && isFile(tPath))
		{
			auto f = File(tPath, "r");
			foreach (rawLine; f.byLine)
			{
				if (!rawLine.canFind("<USER_SETTINGS_CHANGE>"))
					continue;
				auto lineStr = (cast(string) rawLine.idup).strip();
				if (lineStr.length == 0)
					continue;
				try
				{
					auto j = parseJSON(lineStr);
					if (j.type != JSONType.object || "type" !in j.object
						|| j.object["type"].type != JSONType.string
						|| j.object["type"].str != "USER_INPUT"
						|| "content" !in j.object
						|| j.object["content"].type != JSONType.string)
						continue;
					auto parsed = parseAgyModelSettingChange(j.object["content"].str);
					if (parsed.length == 0)
						continue;
					int sIdx = -1;
					if ("step_index" in j.object && j.object["step_index"].type == JSONType.integer)
						sIdx = cast(int) j.object["step_index"].integer;
					transcriptModel = parsed;
					transcriptStep = sIdx;
				}
				catch (Exception e)
				{
					try warningf("agy: unreadable model change in %s: %s", tPath, e.msg);
					catch (Exception) {}
				}
			}
		}
	}
	catch (Exception e)
	{
		try warningf("agy: cannot read model changes of conversation %s: %s", sessionId, e.msg);
		catch (Exception) {}
	}

	if (transcriptModel.length > 0 && (dbModel.length == 0 || transcriptStep > dbStep))
		return transcriptModel;
	if (dbModel.length > 0)
	{
		try
			return canonicalAgyModelId(dbModel, "");
		catch (Exception)
			return dbModel;
	}
	return "";
}

private bool echoCarriesAgyMessage(string echoText, string candidate) pure @safe
{
	if (candidate.length == 0)
		return false;
	size_t from = 0;
	while (from <= echoText.length)
	{
		auto idx = echoText[from .. $].indexOf(candidate);
		if (idx < 0)
			return false;
		size_t at = from + cast(size_t) idx;
		size_t end = at + candidate.length;
		if ((at == 0 || echoText[at - 1] == '\n')
			&& (end == echoText.length || echoText[end] == '\n'))
			return true;
		from = at + 1;
	}
	return false;
}

string stripAgyUserInputTags(string content)
{
	enum openTag = "<USER_REQUEST>";
	enum closeTag = "</USER_REQUEST>";
	auto start = content.indexOf(openTag);
	if (start >= 0)
	{
		auto bodyStart = start + openTag.length;
		auto end = content.indexOf(closeTag, bodyStart);
		auto slice = end >= 0 ? content[bodyStart .. end] : content[bodyStart .. $];
		if (slice.startsWith("\r\n"))
			slice = slice[2 .. $];
		else if (slice.startsWith("\n"))
			slice = slice[1 .. $];
		if (slice.endsWith("\r\n"))
			slice = slice[0 .. $ - 2];
		else if (slice.endsWith("\n"))
			slice = slice[0 .. $ - 1];
		return slice;
	}

	// fallback when agy omitted user_request wrapper tags
	string cleaned = content;
	foreach (tag; ["ADDITIONAL_METADATA", "USER_SETTINGS_CHANGE"])
	{
		auto o = "<" ~ tag ~ ">";
		auto c = "</" ~ tag ~ ">";
		while (true)
		{
			auto oi = cleaned.indexOf(o);
			if (oi < 0)
				break;
			auto ci = cleaned.indexOf(c, oi + o.length);
			if (ci < 0)
			{
				cleaned = cleaned[0 .. oi];
				break;
			}
			cleaned = cleaned[0 .. oi] ~ cleaned[ci + c.length .. $];
		}
	}
	return cleaned.strip();
}

string stripAgyContextSummaryTags(string content)
{
	enum openTag = "<CONTEXT_SUMMARY>";
	enum closeTag = "</CONTEXT_SUMMARY>";
	auto start = content.indexOf(openTag);
	if (start < 0)
		return content.strip();
	auto bodyStart = start + openTag.length;
	auto end = content.indexOf(closeTag, bodyStart);
	auto slice = end >= 0 ? content[bodyStart .. end] : content[bodyStart .. $];
	return slice.strip();
}

// preserve surrounding xml metadata blocks when editing a persisted user prompt
string replaceAgyUserRequestText(string oldContent, string newText)
{
	enum openTag = "<USER_REQUEST>";
	enum closeTag = "</USER_REQUEST>";
	auto start = oldContent.indexOf(openTag);
	if (start >= 0)
	{
		auto bodyStart = start + openTag.length;
		auto end = oldContent.indexOf(closeTag, bodyStart);
		if (end >= 0)
			return oldContent[0 .. start] ~ openTag ~ "\n" ~ newText ~ "\n"
				~ oldContent[end .. $];
	}
	return "<USER_REQUEST>\n" ~ newText ~ "\n</USER_REQUEST>";
}

// recover full tool output when agy truncated the inline step text for context budget
// whether `path` (symlinks resolved) is a file agy saved under a conversation's
// brain/<id>/.system_generated/ dir
private bool isAgyStepOutputFile(string path)
{
	import core.stdc.stdlib : free;
	import core.sys.posix.stdlib : realpath;
	import std.string : fromStringz, toStringz;

	auto resolved = realpath(path.toStringz, null);
	if (resolved is null)
		return false;
	scope (exit) free(resolved);
	auto real_ = resolved.fromStringz.idup;
	enum brainMarker = "/antigravity-cli/brain/";
	auto at = real_.lastIndexOf(brainMarker);
	if (at < 0)
		return false;
	auto rest = real_[at + brainMarker.length .. $];
	auto slash = rest.indexOf('/');
	if (slash < 0)
		return false;
	try
		requireConversationId(rest[0 .. slash]);
	catch (Exception)
		return false;
	return rest[slash .. $].startsWith("/.system_generated/") && rest.indexOf("/../") < 0;
}

private string expandTruncatedAgyToolOutput(string rest)
{
	enum truncPrefix = "The tool's output was truncated due to being too long.";
	if (!rest.startsWith(truncPrefix))
		return rest;

	auto firstNl = rest.indexOf('\n');
	auto firstLine = firstNl >= 0 ? rest[0 .. firstNl] : rest;
	auto uriPos = firstLine.indexOf("file://");
	if (uriPos < 0)
		return rest;

	auto uriSlice = firstLine[uriPos .. $].strip().stripRight(".");
	auto candidate = decodeFileUri(uriSlice);
	if (candidate.length == 0)
		return rest;

	// wrapper directories under cydo-sessions/<name>/antigravity-cli are unlinked on exit,
	// while the symlinked antigravity-cli target remains under <profileRoot>/antigravity-cli
	if (!exists(candidate))
	{
		enum sessMarker = "/cydo-sessions/";
		enum agyMarker = "/antigravity-cli/";
		auto smIdx = candidate.lastIndexOf(sessMarker);
		if (smIdx >= 0)
		{
			auto afterSess = candidate[smIdx + sessMarker.length .. $];
			auto amIdx = afterSess.indexOf(agyMarker);
			if (amIdx >= 0)
				candidate = candidate[0 .. smIdx] ~ afterSess[amIdx .. $];
		}
	}

	if (!exists(candidate) || !isFile(candidate))
		return rest;
	// the sentence and URI are plain text in a tool's output, which a command can print
	// at will; only read agy's own saved step output, never an arbitrary file outside
	// the sandbox the command ran in
	if (!isAgyStepOutputFile(candidate))
		return rest;

	try
	{
		enum size_t maxFullBytes = 1024 * 1024;
		auto total = getSize(candidate);
		if (total <= maxFullBytes)
			return cast(string) read(candidate);

		enum size_t halfBytes = 512 * 1024;
		auto f = File(candidate, "rb");
		auto headBuf = new ubyte[halfBytes];
		auto headSlice = f.rawRead(headBuf);
		f.seek(cast(long) (total - halfBytes));
		auto tailBuf = new ubyte[halfBytes];
		auto tailSlice = f.rawRead(tailBuf);
		return (cast(string) headSlice.idup)
			~ format!"\n... [truncated %d bytes from middle of %d-byte output] ...\n"(
				total - headSlice.length - tailSlice.length, total)
			~ (cast(string) tailSlice.idup);
	}
	catch (Exception)
		return rest;
}

// agy prefixes persisted generic tool results with timestamps and line banners
string stripAgyToolOutputHeader(string content, string toolName,
	out bool hasExitCode, out int exitCode)
{
	hasExitCode = false;
	exitCode = 0;

	string rest = content;
	foreach (_; 0 .. 2)
	{
		if (rest.startsWith("Created At: ") || rest.startsWith("Completed At: "))
		{
			auto nl = rest.indexOf('\n');
			if (nl < 0)
				return "";
			rest = rest[nl + 1 .. $];
		}
	}

	rest = expandTruncatedAgyToolOutput(rest);

	if (toolName == "read_file" && rest.startsWith("Showing lines "))
	{
		auto nl = rest.indexOf('\n');
		if (nl >= 0)
			rest = rest[nl + 1 .. $];
	}
	else if (toolName == "run_command" && rest.startsWith("Command exited with code "))
	{
		auto nl = rest.indexOf('\n');
		auto firstLine = nl >= 0 ? rest[0 .. nl] : rest;
		enum prefix = "Command exited with code ";
		auto codeSlice = firstLine[prefix.length .. $].stripRight(".");
		try
		{
			exitCode = codeSlice.strip().to!int;
			hasExitCode = true;
			rest = nl >= 0 ? rest[nl + 1 .. $] : "";
			if (rest.startsWith("\n"))
				rest = rest[1 .. $];
			enum outHeader = "Command output:\n";
			if (rest.startsWith(outHeader))
				rest = rest[outHeader.length .. $];
		}
		catch (Exception) {}
	}
	return rest;
}

/// Extract the background task id from an agy run_command result that moved to
/// the background after WaitMsBeforeAsync.
string extractAgyBackgroundTaskId(string content)
{
	enum marker = "Tool is running as a background task with task id: ";
	auto idx = content.indexOf(marker);
	if (idx < 0)
		return null;
	auto start = idx + marker.length;
	auto nl = content.indexOf('\n', start);
	auto id = (nl >= 0 ? content[start .. nl] : content[start .. $]).strip();
	return id.length > 0 ? id : null;
}

/// Parse an agy `<SYSTEM_MESSAGE>` background-command completion notification.
/// Returns true only when both the task id and result body match agy's format;
/// callers fall back to showing the full SYSTEM_MESSAGE when this returns false.
bool parseAgyBackgroundTaskCompletion(string sysText, out string taskId, out string resultBody)
{
	taskId = null;
	resultBody = null;

	enum contentPrefix = `content=Task id "`;
	auto start = sysText.indexOf(contentPrefix);
	if (start < 0)
		return false;
	start += contentPrefix.length;

	enum midMarker = `" finished with result:` ~ "\n";
	auto mid = sysText.indexOf(midMarker, start);
	if (mid < 0)
		return false;

	auto id = sysText[start .. mid].strip();
	if (id.length == 0)
		return false;

	auto bodyStart = mid + midMarker.length;
	auto rest = sysText[bodyStart .. $];

	enum closeTag = "</SYSTEM_MESSAGE>";
	auto closeIdx = rest.lastIndexOf(closeTag);
	if (closeIdx >= 0)
		rest = rest[0 .. closeIdx];

	// strip the trailing "Log: file://..." footer agy appends after the output
	auto trimmedEnd = rest.stripRight();
	auto lastNl = trimmedEnd.lastIndexOf('\n');
	if (lastNl >= 0 && trimmedEnd[lastNl + 1 .. $].startsWith("Log: file://"))
		rest = trimmedEnd[0 .. lastNl].stripRight() ~ "\n";

	taskId = id;
	resultBody = rest;
	return true;
}

private JSONFragment buildAgyCommandToolResult(bool hasExitCode, int exitCode, string bgTaskId)
{
	if (hasExitCode && bgTaskId.length > 0)
		return JSONFragment(format!`{"exitCode":%d,"backgroundTaskId":%s}`(exitCode, toJson(bgTaskId)));
	if (bgTaskId.length > 0)
		return JSONFragment(format!`{"backgroundTaskId":%s}`(toJson(bgTaskId)));
	if (hasExitCode)
		return JSONFragment(format!`{"exitCode":%d}`(exitCode));
	return JSONFragment.init;
}

string decodeFileUri(string uri)
{
	string path = uri.strip();
	if (path.startsWith("file:///"))
		path = path["file://".length .. $];
	else if (path.startsWith("file://localhost/"))
		path = path["file://localhost".length .. $];
	else if (path.startsWith("file://"))
		path = path["file://".length .. $];

	auto out_ = appender!string();
	size_t i = 0;
	while (i < path.length)
	{
		if (path[i] == '%' && i + 2 < path.length)
		{
			int hi = hexNibble(path[i + 1]);
			int lo = hexNibble(path[i + 2]);
			if (hi >= 0 && lo >= 0)
			{
				out_.put(cast(char) ((hi << 4) | lo));
				i += 3;
				continue;
			}
		}
		out_.put(path[i]);
		i++;
	}
	auto decoded = out_.data;
	if (decoded.length > 1 && decoded.endsWith("/"))
		decoded = decoded[0 .. $ - 1];
	return decoded;
}

private int hexNibble(char c) pure @safe nothrow @nogc
{
	if (c >= '0' && c <= '9') return c - '0';
	if (c >= 'a' && c <= 'f') return c - 'a' + 10;
	if (c >= 'A' && c <= 'F') return c - 'A' + 10;
	return -1;
}

string extractWorkspacePathFromUris(string workspaceUrisJson)
{
	if (workspaceUrisJson.length == 0)
		return "";
	try
	{
		auto arr = parseJSON(workspaceUrisJson);
		if (arr.type == JSONType.array && arr.array.length > 0
			&& arr.array[0].type == JSONType.string)
			return decodeFileUri(arr.array[0].str);
	}
	catch (Exception) {}
	return "";
}

// std.file.isSymlink throws FileException when the path itself does not exist
private bool safeIsSymlink(string path) nothrow
{
	try
		return isSymlink(path);
	catch (Exception)
		return false;
}

// unlink symlinks without traversing into the real profile directory
void cleanupWrapperDir(string wrapperDir) nothrow
{
	if (wrapperDir.length == 0)
		return;
	try
	{
		if (!exists(wrapperDir) && !safeIsSymlink(wrapperDir))
			return;
		if (safeIsSymlink(wrapperDir) || !isDir(wrapperDir))
		{
			remove(wrapperDir);
			return;
		}
		foreach (DirEntry entry; dirEntries(wrapperDir, SpanMode.shallow, false))
		{
			auto p = entry.name;
			if (safeIsSymlink(p))
				remove(p);
			else if (isDir(p))
				cleanupWrapperDir(p);
			else
				remove(p);
		}
		rmdir(wrapperDir);
	}
	catch (Exception e)
	{
		try warningf("agy: failed to clean wrapper dir %s: %s", wrapperDir, e.msg);
		catch (Exception) {}
	}
}

string[] splitRulePromptChunks(string prompt, size_t maxBytes = agyRuleChunkMaxBytes)
{
	if (prompt.length == 0)
		return null;
	if (prompt.length <= maxBytes)
		return [prompt];

	string[] chunks;
	size_t pos = 0;
	while (pos < prompt.length)
	{
		size_t remaining = prompt.length - pos;
		if (remaining <= maxBytes)
		{
			chunks ~= prompt[pos .. $];
			break;
		}
		size_t end = pos + maxBytes;
		while (end > pos && (cast(ubyte) prompt[end] & 0xC0) == 0x80)
			end--;
		size_t splitAt = end;
		for (size_t k = end; k > pos; k--)
		{
			if (prompt[k - 1] == '\n')
			{
				splitAt = k;
				break;
			}
		}
		if (splitAt == pos)
			splitAt = end;
		chunks ~= prompt[pos .. splitAt];
		pos = splitAt;
	}
	return chunks;
}

private string shellSingleQuote(string s) pure @safe
{
	return "'" ~ s.replace("'", `'\''`) ~ "'";
}

// mid-turn steering: cydo queues each message as its own file, and agy's PreInvocation hook
// (`cydo agy-steer-hook <dir>`, run before every model call of a turn) claims and injects
// them. A message is written whole under a temporary name and renamed into the queue, and a
// reader claims it by renaming it into claimed/, so every message is claimed by exactly one
// reader and no file is ever rewritten in place. The hook deletes what it claimed only after
// writing its answer; anything a killed hook left in claimed/ is picked up at turn end

string agySteerQueuePath(string wrapperDir) pure @safe
{
	return buildPath(wrapperDir, "cydo-steer");
}

private ulong agySteerSequence;

void enqueueAgySteerMessage(string queueDir, string wireContent)
{
	import std.datetime.systime : Clock;

	enforce(queueDir.length > 0, "Antigravity steering queue has no directory");
	mkdirRecurse(queueDir);
	// names sort in send order: the time first, then a counter for sends within one tick
	auto name = format!"%020d-%06d-%s.msg"(Clock.currStdTime, ++agySteerSequence,
		randomUUID().toString());
	auto tmp = buildPath(queueDir, "." ~ name ~ ".tmp");
	write(tmp, wireContent);
	rename(tmp, buildPath(queueDir, name));
}

struct AgySteerClaim
{
	string queueDir;
	string[] messages;
	string[] claimedPaths;
}

/// Claim every queued message, oldest first. With `includeOrphans`, messages
/// left in claimed/ by a reader that never finished (only safe when no hook
/// can be running, i.e. between turns) are taken too.
AgySteerClaim claimAgySteerMessages(string queueDir, bool includeOrphans)
{
	import std.algorithm : sort;

	AgySteerClaim claim;
	claim.queueDir = queueDir;
	if (queueDir.length == 0 || !exists(queueDir))
		return claim;
	auto claimedDir = buildPath(queueDir, "claimed");
	mkdirRecurse(claimedDir);

	static struct Entry { string name; bool alreadyClaimed; }
	Entry[] entries;
	foreach (DirEntry e; dirEntries(queueDir, SpanMode.shallow, false))
		if (e.isFile && e.name.endsWith(".msg") && !baseName(e.name).startsWith("."))
			entries ~= Entry(baseName(e.name), false);
	if (includeOrphans)
		foreach (DirEntry e; dirEntries(claimedDir, SpanMode.shallow, false))
			if (e.isFile && e.name.endsWith(".msg"))
				entries ~= Entry(baseName(e.name), true);
	entries.sort!((a, b) => a.name < b.name);

	foreach (ref entry; entries)
	{
		auto claimed = buildPath(claimedDir, entry.name);
		if (!entry.alreadyClaimed)
		{
			auto queued = buildPath(queueDir, entry.name);
			try
				rename(queued, claimed);
			catch (Exception e)
			{
				if (!exists(queued))
					continue; // another reader claimed it first
				throw e;
			}
		}
		claim.messages ~= readText(claimed);
		claim.claimedPaths ~= claimed;
	}
	return claim;
}

/// The claimed messages were delivered; forget them.
void releaseAgySteerClaim(ref AgySteerClaim claim)
{
	foreach (path; claim.claimedPaths)
		remove(path);
	claim = AgySteerClaim.init;
}

/// The claimed messages were not delivered; put them back in the queue.
void returnAgySteerClaim(ref AgySteerClaim claim)
{
	foreach (path; claim.claimedPaths)
		rename(path, buildPath(claim.queueDir, baseName(path)));
	claim = AgySteerClaim.init;
}

/// Drop every queued and claimed message (the session's pending messages
/// were invalidated or a new session starts).
void clearAgySteerQueue(string queueDir)
{
	if (queueDir.length == 0 || !exists(queueDir))
		return;
	foreach (dir; [queueDir, buildPath(queueDir, "claimed")])
	{
		if (!exists(dir))
			continue;
		string[] doomed;
		foreach (DirEntry e; dirEntries(dir, SpanMode.shallow, false))
			if (e.isFile)
				doomed ~= e.name;
		foreach (path; doomed)
			remove(path);
	}
}

// invoked synchronously by agy before each model call during a turn so user messages
// sent mid-turn in cydo are injected immediately rather than waiting for turn end
void runAgySteerHook(string queueDir)
{
	import std.stdio : stdin, stdout;

	try
	{
		ubyte[4096] sink;
		while (stdin.rawRead(sink[]).length > 0) {}
	}
	catch (Exception) {}

	auto claim = claimAgySteerMessages(queueDir, false);
	if (claim.messages.length == 0)
	{
		stdout.writeln("{}");
		stdout.flush();
		return;
	}

	JSONValue arr = parseJSON(`[]`);
	foreach (msg; claim.messages)
	{
		JSONValue stepObj = parseJSON(`{}`);
		stepObj.object["userMessage"] = JSONValue(msg);
		arr.array ~= stepObj;
	}
	JSONValue outObj = parseJSON(`{}`);
	outObj.object["injectSteps"] = arr;
	try
	{
		stdout.writeln(outObj.toString());
		stdout.flush();
	}
	catch (Exception e)
	{
		// not delivered: back to the queue, where the turn-end drain sends them on stdin
		returnAgySteerClaim(claim);
		throw e;
	}
	releaseAgySteerClaim(claim);
}

// wrapper dirs of one-shot completions still running in this process, which the
// sweep below must leave alone
private bool[string] liveOneShotWrapperDirs;
private bool[string] sweptSessionRoots;

// remove what earlier cydo versions and crashed runs left in cydo-sessions/: one-shot
// dirs (random suffix) not in use, and per-task dirs from before task dirs were stable
// (task-<tid>-<uuid>); runs once per profile root and process
private void sweepStaleWrapperDirs(string sessionsRoot)
{
	import std.regex : ctRegex, matchFirst;

	if (sessionsRoot in sweptSessionRoots)
		return;
	sweptSessionRoots[sessionsRoot] = true;
	enum uuidPattern = `[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}`;
	auto stale = ctRegex!(`^(oneshot|task-[0-9]+)-` ~ uuidPattern ~ `$`);
	string[] doomed;
	try
		foreach (DirEntry entry; dirEntries(sessionsRoot, SpanMode.shallow, false))
			if (!matchFirst(baseName(entry.name), stale).empty && entry.name !in liveOneShotWrapperDirs)
				doomed ~= entry.name;
	catch (Exception e)
		warningf("agy: could not list %s for stale wrapper dirs: %s", sessionsRoot, e.msg);
	foreach (dir; doomed)
		cleanupWrapperDir(dir);
}

// agy lacks --mcp-config and --append-system-prompt flags, so isolate per-task
// config/mcp_config.json and config/rules/ inside a symlinked --gemini_dir wrapper.
// agy hands the model paths under the wrapper (scratch dirs, transcript and tool
// output paths), so a task's wrapper is `cydo-sessions/<label>` for as long as the
// task exists: kept across respawns and cydo restarts and rebuilt in place, where only
// what cydo puts there (the top-level symlinks and config/) is replaced and anything
// agy or the model created stays. Without `stable` the dir gets a random suffix and
// belongs to the caller (one-shot completions)
string prepareAgyWrapperDir(string profileRoot, string label, int tid,
	const ref SessionConfig config, bool includeCydoMcp, bool stable = false)
{
	enforce(profileRoot.length > 0, "Antigravity profile root must not be empty");
	mkdirRecurse(profileRoot);
	auto sessionsRoot = buildPath(profileRoot, "cydo-sessions");
	mkdirRecurse(sessionsRoot);
	sweepStaleWrapperDirs(sessionsRoot);

	auto wrapperDir = buildPath(sessionsRoot,
		stable ? label : format!"%s-%s"(label, randomUUID().toString()));
	auto wrapperConfigDir = buildPath(wrapperDir, "config");
	auto wrapperRulesDir = buildPath(wrapperConfigDir, "rules");
	if (stable && exists(wrapperDir))
	{
		string[] replaced;
		foreach (DirEntry entry; dirEntries(wrapperDir, SpanMode.shallow, false))
			if (safeIsSymlink(entry.name) || baseName(entry.name) == "config")
				replaced ~= entry.name;
		foreach (path; replaced)
		{
			if (safeIsSymlink(path))
				remove(path);
			else
				cleanupWrapperDir(path);
		}
		// messages queued for a session that is gone were never delivered, and their
		// senders were told as much when it ended
		clearAgySteerQueue(agySteerQueuePath(wrapperDir));
	}
	mkdirRecurse(wrapperRulesDir);

	auto realAgyDir = buildPath(profileRoot, "antigravity-cli");
	if (!exists(realAgyDir) && !safeIsSymlink(realAgyDir))
		mkdirRecurse(realAgyDir);

	foreach (DirEntry entry; dirEntries(profileRoot, SpanMode.shallow, false))
	{
		auto name = baseName(entry.name);
		if (name == "config" || name == "cydo-sessions" || name == "cydo-media")
			continue;
		auto link = buildPath(wrapperDir, name);
		if (exists(link) || safeIsSymlink(link))
		{
			// something agy or the model made in the wrapper under the same name
			warningf("agy: %s shadows %s in the wrapper; leaving it", link, entry.name);
			continue;
		}
		symlink(entry.name, link);
	}

	auto realConfigDir = buildPath(profileRoot, "config");
	if (exists(realConfigDir) && isDir(realConfigDir))
	{
		foreach (DirEntry entry; dirEntries(realConfigDir, SpanMode.shallow, false))
		{
			auto name = baseName(entry.name);
			if (name == "mcp_config.json" || name == "hooks.json" || name == "rules")
				continue;
			symlink(entry.name, buildPath(wrapperConfigDir, name));
		}

		auto realRulesDir = buildPath(realConfigDir, "rules");
		if (exists(realRulesDir) && isDir(realRulesDir))
		{
			foreach (DirEntry entry; dirEntries(realRulesDir, SpanMode.shallow, false))
				symlink(entry.name, buildPath(wrapperRulesDir, baseName(entry.name)));
		}
	}

	if (config.appendSystemPrompt.length > 0)
	{
		// agy ignores a rules/*.md file that lacks a trigger in its frontmatter
		// (verified against agy 1.4.11: such a file never reaches the model)
		enum frontmatter = "---\ntrigger: always_on\n---\n";
		auto chunks = splitRulePromptChunks(config.appendSystemPrompt);
		foreach (idx, chunk; chunks)
		{
			auto rulePath = buildPath(wrapperRulesDir,
				format!"zz-cydo-system-%02d.md"(idx + 1));
			write(rulePath, frontmatter ~ chunk);
		}
	}

	JSONValue mcpRoot = parseJSON(`{"mcpServers":{}}`);
	if (includeCydoMcp)
	{
		auto realMcpPath = buildPath(realConfigDir, "mcp_config.json");
		if (exists(realMcpPath) && isFile(realMcpPath))
		{
			try
			{
				auto raw = readText(realMcpPath).strip();
				if (raw.length > 0)
				{
					auto parsed = parseJSON(raw);
					if (parsed.type == JSONType.object)
					{
						mcpRoot = parsed;
						if ("mcpServers" !in mcpRoot.object
							|| mcpRoot.object["mcpServers"].type != JSONType.object)
							mcpRoot.object["mcpServers"] = parseJSON(`{}`);
					}
				}
			}
			catch (Exception e)
				tracef("agy: ignoring malformed %s: %s", realMcpPath, e.msg);
		}

		if (config.mcpSocketPath.length > 0)
		{
			JSONValue cydoServer = parseJSON(`{}`);
			cydoServer.object["command"] = JSONValue(cydoBinaryPath);
			cydoServer.object["args"] = JSONValue([JSONValue("mcp-server")]);

			JSONValue envObj = parseJSON(`{}`);
			envObj.object["CYDO_TID"] = JSONValue(to!string(tid));
			envObj.object["CYDO_SOCKET"] = JSONValue(config.mcpSocketPath.nonNull);
			envObj.object["CYDO_TOOL_PLACEHOLDERS"] = JSONValue(toJson(config.toolPlaceholders));
			envObj.object["CYDO_INCLUDE_TOOLS"] = JSONValue(
				config.includeTools is null ? "" : config.includeTools.join(","));
			cydoServer.object["env"] = envObj;

			mcpRoot.object["mcpServers"].object["cydo"] = cydoServer;
		}
	}

	write(buildPath(wrapperConfigDir, "mcp_config.json"), mcpRoot.toString());

	// merge any user hooks.json with cydo's mid-turn steering PreInvocation hook
	JSONValue hooksRoot = parseJSON(`{}`);
	auto realHooksPath = buildPath(realConfigDir, "hooks.json");
	if (exists(realHooksPath) && isFile(realHooksPath))
	{
		try
		{
			auto rawHooks = readText(realHooksPath).strip();
			if (rawHooks.length > 0)
			{
				auto parsedHooks = parseJSON(rawHooks);
				if (parsedHooks.type == JSONType.object)
					hooksRoot = parsedHooks;
			}
		}
		catch (Exception e)
			tracef("agy: ignoring malformed %s: %s", realHooksPath, e.msg);
	}
	if (includeCydoMcp && cydoBinaryPath.length > 0)
	{
		auto hookCmd = shellSingleQuote(cydoBinaryPath) ~ " agy-steer-hook "
			~ shellSingleQuote(agySteerQueuePath(wrapperDir));
		JSONValue handler = parseJSON(`{"type":"command"}`);
		handler.object["command"] = JSONValue(hookCmd);
		JSONValue spec = parseJSON(`{}`);
		spec.object["PreInvocation"] = JSONValue([handler]);
		hooksRoot.object["cydo-steering"] = spec;
	}
	if (hooksRoot.object.length > 0)
		write(buildPath(wrapperConfigDir, "hooks.json"), hooksRoot.toString());

	return wrapperDir;
}

private string sqliteColumnText(sqlite3_stmt* stmt, int col) nothrow
{
	auto ptr = sqlite3_column_text(stmt, col);
	if (ptr is null)
		return "";
	auto len = sqlite3_column_bytes(stmt, col);
	if (len <= 0)
		return "";
	return (cast(const(char)*) ptr)[0 .. cast(size_t) len].idup;
}

private void sqliteBindTextSafe(sqlite3_stmt* stmt, int idx, string text) nothrow
{
	static immutable char[1] dummy = ['\0'];
	auto ptr = text.length > 0 ? text.ptr : dummy.ptr;
	sqlite3_bind_text(stmt, idx, ptr, cast(int) text.length, SQLITE_TRANSIENT);
}

// resolve an agent_turn boundary anchor (`step:N`) back to the first step of that assistant turn
// so undo truncation removes every tool call in the turn rather than leaving earlier steps orphaned
string resolveAgyUndoAnchor(string content, string anchor)
{
	int targetIdx;
	if (!parseAgyStepAnchor(anchor, targetIdx))
		return anchor;

	static struct StepKindEntry
	{
		int stepIdx;
		bool isUserBoundary;
	}

	StepKindEntry[] entries;
	foreach (rawLine; content.lineSplitter)
	{
		auto trimmed = rawLine.strip();
		if (trimmed.length == 0)
			continue;
		try
		{
			auto j = parseJSON(trimmed);
			if (j.type != JSONType.object || "step_index" !in j.object)
				continue;
			auto idxVal = j.object["step_index"];
			if (idxVal.type != JSONType.integer && idxVal.type != JSONType.uinteger)
				continue;
			int idx = cast(int) idxVal.integer;
			string typ = ("type" in j.object && j.object["type"].type == JSONType.string)
				? j.object["type"].str : "";
			string src = ("source" in j.object && j.object["source"].type == JSONType.string)
				? j.object["source"].str : "";
			string body = ("content" in j.object && j.object["content"].type == JSONType.string)
				? j.object["content"].str : "";
			bool isUser = (typ == "USER_INPUT" && isCanonicalAgyUserInput(src, body));
			entries ~= StepKindEntry(idx, isUser);
		}
		catch (Exception) {}
	}

	ptrdiff_t pos = -1;
	foreach (i, ref e; entries)
	{
		if (e.stepIdx == targetIdx)
		{
			pos = cast(ptrdiff_t) i;
			break;
		}
	}
	if (pos < 0 || entries[pos].isUserBoundary)
		return anchor;

	ptrdiff_t firstOfTurn = pos;
	while (firstOfTurn > 0 && !entries[firstOfTurn - 1].isUserBoundary)
		firstOfTurn--;

	return format!"step:%d"(entries[firstOfTurn].stepIdx);
}

class AgyAgent : CompanionHistoryAgent
{
	private ModelSpec[string] modelAliasOverrides_;
	private string[string][string] registeredHistoryPaths_;
	string contextWindow = "900K";

	private static struct PendingReplayTool
	{
		string itemId;
		string rawToolName;
		string canonicalName;
	}

	private bool replayInitEmitted_;
	private bool replayTurnOpen_;
	private int replayAssistantTurnFirstLine_;
	private void delegate(int first, int last) replayTurnSpanHandler_;
	private PendingReplayTool[] replayPendingTools_;
	private string replayParentToolUseId_;
	private bool replayIsSidechain_;
	private string replayCurrentModel_;
	private string[int] replayStepModels_;

	void setSystemKeyword(string keyword) {}

	bool[int] historyLinesDependentOn(string content, scope bool delegate(int line) dropped, string path = null)
	{
		return null;
	}

	@property bool supportsJsonlMessageEditing() const { return true; }

	bool historyRecordIdMatchesLine(string line, int lineNum, string recordId)
	{
		return forkIdMatchesLine(line, lineNum, recordId);
	}

	bool isHistoryPrompt(string rawLine)
	{
		return isUserMessageLine(rawLine);
	}

	import std.typecons : Nullable;

	Nullable!AbsTime workRecordTime(string rawLine)
	{
		import ae.utils.json : JSONOptional, JSONPartial, jsonParse;
		import cydo.protocol : parseIso8601Timestamp;

		@JSONPartial static struct Probe
		{
			@JSONOptional string type;
			@JSONOptional string created_at;
		}
		try
		{
			auto p = jsonParse!Probe(rawLine);
			if (p.created_at.length == 0)
				return Nullable!AbsTime.init;
			return Nullable!AbsTime(parseIso8601Timestamp(p.created_at));
		}
		catch (Exception)
		{
			return Nullable!AbsTime.init;
		}
	}

	void configureSandbox(ref SandboxPaths paths, ref string[string] env)
	{
		foreach (path; executableMountPaths(resolveExecutablePath(executableName(env), env)))
			paths.requireReadVisible(path,
				SandboxPathOrigin(SandboxPathOriginKind.agentRequirement, "agy",
					"Antigravity executable"));

		paths.requireReadVisible(cydoBinaryDir(),
			SandboxPathOrigin(SandboxPathOriginKind.agentRequirement, "agy",
				"CyDo binary"));

		if ("PATH" !in env)
		{
			auto hostPath = effectiveEnvValue(env, "PATH", "");
			if (hostPath.length > 0)
				env["PATH"] = hostPath;
		}

		foreach (key; ["GEMINI_API_KEY", "GOOGLE_API_KEY", "HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY"])
		{
			if (key !in env)
			{
				auto val = environment.get(key, "");
				if (val.length > 0)
					env[key] = val;
			}
		}
	}

	@property string gitName() { return "Antigravity"; }
	@property string gitEmail() { return "noreply@google.com"; }
	override @property AgentDriver driver() { return AgentDriver.agy; }

	override @property NativeHistoryRule nativeHistoryRule()
	{
		return NativeHistoryRule(
			AgentDriver.agy,
			"ANTIGRAVITY_GEMINI_DIR",
			".gemini",
			null,
		);
	}

	string executableName(string[string] env)
	{
		return effectiveEnvValue(env, "CYDO_AGY_BIN", "agy");
	}

	// wrapperDir is a directory rather than a regular file, kept for the task's lifetime
	@property string lastMcpConfigPath() { return null; }
	@property bool needsBash() { return false; }
	@property bool supportsFileRevert() { return false; }
	@property bool supportsLiveModelChange() { return true; }
	@property const(string)[] effortLevels() { return ["low", "medium", "high", "xhigh", "max"]; }
	@property bool supportsDeveloperPrompt() { return true; }

	RewindResult rewindFiles(string sessionId, string afterUuid, ProcessLaunch launch)
	{
		return RewindResult(false, "file revert is not supported by the agy driver");
	}

	void setModelAliases(ModelSpec[string] aliases)
	{
		modelAliasOverrides_ = aliases;
	}

	// bare family slugs (such as gemini-4-argon) resolve to medium effort in agy;
	// map shorthand convenience names so /model argon and /model best also work
	package(cydo) static string defaultModelForClass(string modelClass) pure @safe
	{
		switch (modelClass.strip())
		{
			case "small":  return "gemini-3.8-flash-low";
			case "medium": return "gemini-3.8-flash";
			case "large":  return "gemini-4-argon";
			case "argon":  return "gemini-4-argon";
			case "best":   return "gemini-4-argon-high";
			case "flash":  return "gemini-3.8-flash";
			case "opus":   return "claude-opus-5-5";
			case "sonnet": return "claude-sonnet-5-5";
			default:       return modelClass;
		}
	}

	ModelSpec resolveModelSpec(string modelClass)
	{
		ModelSpec spec;
		if (auto p = modelClass in modelAliasOverrides_)
			spec = *p;
		if (spec.model.length == 0)
			spec.model = defaultModelForClass(modelClass);
		return spec;
	}

	static string transcriptFullPath(string profileRoot, string sessionId)
	{
		return buildPath(profileRoot, "antigravity-cli", "brain", sessionId,
			".system_generated", "logs", "transcript_full.jsonl");
	}

	static string transcriptCompactPath(string profileRoot, string sessionId)
	{
		return buildPath(profileRoot, "antigravity-cli", "brain", sessionId,
			".system_generated", "logs", "transcript.jsonl");
	}

	static string conversationDbPath(string profileRoot, string sessionId)
	{
		return buildPath(profileRoot, "antigravity-cli", "conversations", sessionId ~ ".db");
	}

	static string summariesDbPath(string profileRoot)
	{
		return buildPath(profileRoot, "antigravity-cli", "conversation_summaries.db");
	}

	AgentSession createSession(int tid, string resumeSessionId, ProcessLaunch launch,
		SessionConfig config = SessionConfig.init)
	{
		auto profile = launch.nativeHistoryProfile;
		enforce(profile.driver == AgentDriver.agy,
			"Antigravity session requires an agy native history profile");

		auto wrapperDir = prepareAgyWrapperDir(profile.root,
			format!"task-%d"(tid), tid, config, true, true);
		auto agyBin = launch.executablePath.length > 0
			? launch.executablePath
			: executableName(launch.sandbox.env);

		SessionConfig resolvedCfg = config;
		// when resuming an existing conversation without an explicit per-task model
		// override, continue on the model the conversation last used so importing or
		// resuming never switches between partner and Gemini models behind the user's back
		if (!resolvedCfg.modelOverridden && resumeSessionId.length > 0)
		{
			auto persisted = persistedSessionModel(resumeSessionId, profile);
			if (persisted.length > 0)
			{
				resolvedCfg.model = persisted;
				resolvedCfg.effort = "";
			}
		}
		if (resolvedCfg.model.length > 0)
		{
			auto spec = resolveModelSpec(resolvedCfg.model);
			resolvedCfg.model = spec.model;
			if (resolvedCfg.effort.length == 0 && spec.effort.length > 0)
				resolvedCfg.effort = spec.effort;
		}

		return new AgySession(agyBin, resumeSessionId, launch.wrapperPrefix,
			profile.root, wrapperDir, resolvedCfg,
			(string sessionId) {
				registerHistoryPath(sessionId,
					transcriptFullPath(profile.root, sessionId), profile);
			},
			contextWindow, launch.bwrapIndex);
	}

	string historyPath(string sessionId, const ref NativeHistoryProfile profile)
	{
		enforce(profile.driver == AgentDriver.agy,
			"Antigravity history lookup requires an agy native history profile");
		if (sessionId.length == 0 || profile.root.length == 0)
			return null;

		if (auto byRoot = profile.root in registeredHistoryPaths_)
			if (auto p = sessionId in *byRoot)
				return *p;

		auto fullPath = transcriptFullPath(profile.root, sessionId);
		if (exists(fullPath))
			return fullPath;
		auto compactPath = transcriptCompactPath(profile.root, sessionId);
		if (exists(compactPath))
			return compactPath;
		if (exists(conversationDbPath(profile.root, sessionId)))
			return fullPath;
		return null;
	}

	void registerHistoryPath(string sessionId, string path,
		const ref NativeHistoryProfile profile)
	{
		enforce(profile.driver == AgentDriver.agy,
			"Antigravity history registration requires an agy native history profile");
		if (sessionId.length == 0 || path.length == 0 || profile.root.length == 0)
			return;
		registeredHistoryPaths_[profile.root][sessionId] = path;
	}

	string createHistoryForkDestination(string sessionId, string sourceHistoryPath,
		const ref NativeHistoryProfile profile)
	{
		enforce(profile.driver == AgentDriver.agy,
			"Antigravity fork destination requires an agy native history profile");
		return transcriptFullPath(profile.root, sessionId);
	}

	DiscoveredSession[] enumerateAllSessions(const ref NativeHistoryProfile profile)
	{
		enforce(profile.driver == AgentDriver.agy,
			"Antigravity session enumeration requires an agy native history profile");
		if (profile.root.length == 0)
			return [];

		DiscoveredSession[] result;
		bool[string] seenIds;
		bool[string] excludedSubagentIds;

		auto sumDb = summariesDbPath(profile.root);
		if (exists(sumDb) && isFile(sumDb))
		{
			sqlite3* db = null;
			if (sqlite3_open_v2(sumDb.toStringz, &db, SQLITE_OPEN_READONLY, null) == SQLITE_OK)
			{
				scope (exit) sqlite3_close(db);
				sqlite3_busy_timeout(db, 2000);

				sqlite3_stmt* stmt = null;
				enum sql = "SELECT conversation_id, workspace_uris, parent_conversation_id, nesting_depth FROM conversation_summaries;";
				if (sqlite3_prepare_v2(db, sql.ptr, cast(int) sql.length, &stmt, null) == SQLITE_OK)
				{
					scope (exit) sqlite3_finalize(stmt);
					while (sqlite3_step(stmt) == SQLITE_ROW)
					{
						auto cid = sqliteColumnText(stmt, 0);
						if (cid.length == 0)
							continue;
						auto wsUris = sqliteColumnText(stmt, 1);
						auto parentCid = sqliteColumnText(stmt, 2);
						auto depth = sqlite3_column_int64(stmt, 3);
						if (parentCid.length > 0 || depth > 0)
						{
							excludedSubagentIds[cid] = true;
							continue;
						}
						seenIds[cid] = true;

						auto histPath = transcriptFullPath(profile.root, cid);
						if (!exists(histPath))
						{
							auto compact = transcriptCompactPath(profile.root, cid);
							if (exists(compact))
								histPath = compact;
							else
								continue;
						}

						try
						{
							DiscoveredSession ds;
							ds.sessionId = cid;
							ds.mtime = timeLastModified(histPath).stdTime;
							ds.exactHistoryPath = histPath;
							result ~= ds;
						}
						catch (Exception e)
							tracef("agy enumerateAllSessions: stat failed for %s: %s", histPath, e.msg);
					}
				}
			}
		}

		auto brainDir = buildPath(profile.root, "antigravity-cli", "brain");
		if (exists(brainDir) && isDir(brainDir))
		{
			try
			{
				foreach (DirEntry entry; dirEntries(brainDir, SpanMode.shallow, false))
				{
					if (!entry.isDir)
						continue;
					auto cid = baseName(entry.name);
					if (cid in seenIds || cid in excludedSubagentIds)
						continue;
					auto histPath = transcriptFullPath(profile.root, cid);
					if (!exists(histPath))
					{
						auto compact = transcriptCompactPath(profile.root, cid);
						if (exists(compact))
							histPath = compact;
						else
							continue;
					}
					DiscoveredSession ds;
					ds.sessionId = cid;
					ds.mtime = timeLastModified(histPath).stdTime;
					ds.exactHistoryPath = histPath;
					result ~= ds;
				}
			}
			catch (Exception e)
				tracef("agy enumerateAllSessions: brain scan error: %s", e.msg);
		}
		return result;
	}

	SessionMeta readSessionMeta(const ref DiscoveredSession session)
	{
		if (session.exactHistoryPath.length == 0 || !exists(session.exactHistoryPath))
			return SessionMeta.init;

		SessionMeta meta;
		string firstUserPrompt;

		try
		{
			auto agyRoot = dirName(dirName(dirName(dirName(dirName(session.exactHistoryPath)))));
			auto sumDb = buildPath(agyRoot, "conversation_summaries.db");
			if (exists(sumDb) && isFile(sumDb))
			{
				sqlite3* db = null;
				if (sqlite3_open_v2(sumDb.toStringz, &db, SQLITE_OPEN_READONLY, null) == SQLITE_OK)
				{
					scope (exit) sqlite3_close(db);
					sqlite3_busy_timeout(db, 2000);
					sqlite3_stmt* stmt = null;
					enum sql = "SELECT title, workspace_uris FROM conversation_summaries WHERE conversation_id = ?;";
					if (sqlite3_prepare_v2(db, sql.ptr, cast(int) sql.length, &stmt, null) == SQLITE_OK)
					{
						scope (exit) sqlite3_finalize(stmt);
						sqliteBindTextSafe(stmt, 1, session.sessionId);
						if (sqlite3_step(stmt) == SQLITE_ROW)
						{
							auto dbTitle = sqliteColumnText(stmt, 0).strip();
							if (dbTitle.length > 0)
								meta.title = truncateTitle(dbTitle, 80);
							if (meta.projectPath.length == 0)
								meta.projectPath = extractWorkspacePathFromUris(sqliteColumnText(stmt, 1));
						}
					}
				}
			}
		}
		catch (Exception) {}

		try
		{
			auto f = File(session.exactHistoryPath, "r");
			int scanned = 0;
			foreach (rawLine; f.byLine)
			{
				if (scanned++ > 200)
					break;
				string lineStr = cast(string) rawLine.idup;
				auto text = extractUserText(lineStr);
				if (text.length > 0)
				{
					firstUserPrompt = text;
					break;
				}
			}
		}
		catch (Exception e)
			tracef("agy readSessionMeta(%s): error: %s", session.sessionId, e.msg);

		if (firstUserPrompt.length > 0 && meta.title.length == 0)
			meta.title = truncateTitle(firstUserPrompt, 80);
		string agyRoot, parsedId;
		if (parseAgyTranscriptLocator(session.exactHistoryPath, agyRoot, parsedId))
			meta.model = readPersistedAgyModel(dirName(agyRoot), session.sessionId);
		return meta;
	}

	private string lastSubagentToolItemId_;
	private string lastSubagentToolOutput_;
	private string[string] replayBgTaskItemIds_;

	HistoryReplay createHistoryReplay()
	{
		return createHistoryReplay(null, null);
	}

	HistoryReplay createHistoryReplay(string historyPath,
		void delegate(int first, int last) onTurnSpan = null)
	{
		resetHistoryReplay(historyPath);
		replayTurnSpanHandler_ = onTurnSpan;
		return HistoryReplay(&translateHistoryLine, () => TranslatedEvent[].init);
	}

	void resetHistoryReplay(string historyPath = null)
	{
		replayInitEmitted_ = false;
		replayTurnOpen_ = false;
		replayAssistantTurnFirstLine_ = 0;
		replayTurnSpanHandler_ = null;
		replayPendingTools_ = null;
		replayParentToolUseId_ = null;
		replayIsSidechain_ = false;
		replayCurrentModel_ = null;
		replayStepModels_ = null;
		lastSubagentToolItemId_ = null;
		lastSubagentToolOutput_ = null;
		replayBgTaskItemIds_ = null;

		string agyRoot, sid;
		if (parseAgyTranscriptLocator(historyPath, agyRoot, sid))
		{
			replayStepModels_ = readAgyStoreStepModels(agyRoot, sid);
			int earliestStep = int.max;
			foreach (step, model; replayStepModels_)
			{
				if (step < earliestStep && model.length > 0)
				{
					earliestStep = step;
					try
						replayCurrentModel_ = canonicalAgyModelId(model, "");
					catch (Exception)
						replayCurrentModel_ = model;
				}
			}
		}
	}

	private static string extractUuidCandidate(string text)
	{
		if (text.length < 36)
			return "";
		for (size_t i = 0; i + 36 <= text.length; i++)
		{
			auto s = text[i .. i + 36];
			if (s[8] != '-' || s[13] != '-' || s[18] != '-' || s[23] != '-')
				continue;
			bool ok = true;
			foreach (idx, ch; s)
			{
				if (idx == 8 || idx == 13 || idx == 18 || idx == 23)
					continue;
				if (!((ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'f') || (ch >= 'A' && ch <= 'F')))
				{
					ok = false;
					break;
				}
			}
			if (ok)
				return s;
		}
		return "";
	}

	private static string mimeTypeForExtension(string ext)
	{
		switch (ext.toLower())
		{
			case ".png":  return "image/png";
			case ".jpg":
			case ".jpeg": return "image/jpeg";
			case ".gif":  return "image/gif";
			case ".webp": return "image/webp";
			case ".svg":  return "image/svg+xml";
			default:      return "image/png";
		}
	}

	TranslatedEvent[] translateHistoryLine(string line, int lineNum)
	{
		lastSubagentToolItemId_ = null;
		lastSubagentToolOutput_ = null;

		auto trimmed = line.strip();
		if (trimmed.length == 0)
			return [];

		JSONValue j;
		try
			j = parseJSON(trimmed);
		catch (Exception)
			return [];

		if (j.type != JSONType.object || "step_index" !in j.object || "type" !in j.object)
			return [];

		auto idxVal = j.object["step_index"];
		if (idxVal.type != JSONType.integer && idxVal.type != JSONType.uinteger)
			return [];
		int stepIdx = cast(int) idxVal.integer;
		string anchor = format!"step:%d"(stepIdx);
		string prefix = replayParentToolUseId_.length > 0 ? replayParentToolUseId_ ~ ":" : "";

		string typ = j.object["type"].type == JSONType.string ? j.object["type"].str : "";
		string src = ("source" in j.object && j.object["source"].type == JSONType.string)
			? j.object["source"].str : "";
		string status = ("status" in j.object && j.object["status"].type == JSONType.string)
			? j.object["status"].str : "";
		string createdAt = ("created_at" in j.object && j.object["created_at"].type == JSONType.string)
			? j.object["created_at"].str : "";
		string content = ("content" in j.object && j.object["content"].type == JSONType.string)
			? j.object["content"].str : "";

		AbsTime ts = parseAgyTimestamp(createdAt);
		TranslatedEvent[] events;

		string userChangedModel = (!replayIsSidechain_ && typ == "USER_INPUT")
			? parseAgyModelSettingChange(content)
			: "";

		// imported native transcripts lack an init record, so synthesize one once
		// to activate agy tool renderers and hide unsupported file-revert controls
		if (!replayInitEmitted_ && !replayIsSidechain_)
		{
			replayInitEmitted_ = true;
			if (userChangedModel.length > 0)
			{
				replayCurrentModel_ = userChangedModel;
				userChangedModel = "";
			}
			SessionInitEvent initEv;
			initEv.agent = "agy";
			if (replayCurrentModel_.length > 0)
				initEv.model = replayCurrentModel_;
			initEv.supports_file_revert = false;
			events ~= TranslatedEvent(toJson(initEv), null, ts, 0);
		}

		if (typ == "USER_INPUT")
		{
			if (!replayIsSidechain_ && isCanonicalAgyUserInput(src, content))
				replayAssistantTurnFirstLine_ = 0;
			replayPendingTools_ = null;
			if (replayTurnOpen_)
			{
				TurnStopEvent stopEv;
				if (!replayIsSidechain_ && replayCurrentModel_.length > 0)
					stopEv.model = replayCurrentModel_;
				if (replayParentToolUseId_.length > 0)
					stopEv.parent_tool_use_id = replayParentToolUseId_;
				if (replayIsSidechain_)
					stopEv.is_sidechain = true;
				events ~= TranslatedEvent(toJson(stopEv), null, ts, 0);
				replayTurnOpen_ = false;
			}

			if (isAgyContextSummaryContent(content))
			{
				SessionCompactedEvent compEv;
				compEv.compact_metadata.trigger = "auto";
				events ~= TranslatedEvent(toJson(compEv),
					replayIsSidechain_ ? null : line, ts, replayIsSidechain_ ? 0 : lineNum);

				auto summaryBody = stripAgyContextSummaryTags(content);
				if (summaryBody.length > 0)
				{
					ContentBlock scb;
					scb.type = "text";
					scb.text = summaryBody;
					ItemStartedEvent sumItem;
					sumItem.item_id = prefix ~ anchor ~ ":summary";
					sumItem.item_type = "user_message";
					sumItem.text = summaryBody;
					sumItem.content = [scb];
					sumItem.is_replay = true;
					sumItem.is_meta = true;
					sumItem.isCompactSummary = true;
					if (replayParentToolUseId_.length > 0)
						sumItem.parent_tool_use_id = replayParentToolUseId_;
					if (replayIsSidechain_)
						sumItem.is_sidechain = true;
					events ~= TranslatedEvent(toJson(sumItem), null, ts, 0);
				}
				return events;
			}

			auto cleanText = stripAgyUserInputTags(content);
			ContentBlock[] blocks;
			if (cleanText.length > 0)
			{
				ContentBlock tb;
				tb.type = "text";
				tb.text = cleanText;
				blocks ~= tb;
			}
			if ("media" in j.object && j.object["media"].type == JSONType.array
				&& j.object["media"].array.length > 0)
			{
				foreach (m; j.object["media"].array)
				{
					if (m.type != JSONType.object)
						continue;
					string uri = ("uri" in m.object && m.object["uri"].type == JSONType.string)
						? m.object["uri"].str : "";
					string mime = ("mime_type" in m.object && m.object["mime_type"].type == JSONType.string)
						? m.object["mime_type"].str : "";
					if (uri.length == 0)
						continue;
					auto imgPath = decodeFileUri(uri);
					auto imgMime = mime.length > 0 ? mime : mimeTypeForExtension(extension(imgPath));
					// only images, and not huge ones: every replay of the conversation inlines them
					enum ulong maxInlineImageBytes = 10 * 1024 * 1024;
					if (imgPath.length > 0 && imgMime.startsWith("image/") && exists(imgPath)
						&& isFile(imgPath) && getSize(imgPath) <= maxInlineImageBytes)
					{
						try
						{
							auto rawBytes = cast(const(ubyte)[]) read(imgPath);
							ContentBlock ib;
							ib.type = "image";
							ib.media_type = imgMime;
							ib.data = Base64.encode(rawBytes);
							blocks ~= ib;
						}
						catch (Exception) {}
					}
					else if (imgPath.length > 0)
					{
						import std.path : baseName;
						ContentBlock fb;
						fb.type = "file";
						fb.name = baseName(imgPath);
						fb.media_type = imgMime;
						blocks ~= fb;
					}
				}
			}

			ItemStartedEvent uev;
			uev.item_id = prefix ~ anchor;
			uev.item_type = "user_message";
			uev.text = cleanText;
			if (blocks.length > 0)
				uev.content = blocks;
			uev.is_replay = true;

			bool isExplicitUser = isCanonicalAgyUserInput(src, content);
			if (!isExplicitUser)
				uev.is_meta = true;
			else if (src == "SYSTEM_SDK")
				uev.is_steering = true;
			if (!replayIsSidechain_ && isExplicitUser)
				uev.uuid = anchor;
			if (replayParentToolUseId_.length > 0)
				uev.parent_tool_use_id = replayParentToolUseId_;
			if (replayIsSidechain_)
				uev.is_sidechain = true;

			events ~= TranslatedEvent(toJson(uev),
				replayIsSidechain_ ? null : line, ts, replayIsSidechain_ ? 0 : lineNum);
			if (userChangedModel.length > 0 && userChangedModel != replayCurrentModel_)
			{
				replayCurrentModel_ = userChangedModel;
				SessionMetadataEvent metaEv;
				metaEv.model = replayCurrentModel_;
				events ~= TranslatedEvent(toJson(metaEv), null, ts, 0);
			}
			return events;
		}

		if (typ == "PLANNER_RESPONSE")
		{
			if (!replayIsSidechain_ && replayAssistantTurnFirstLine_ == 0 && lineNum > 0)
				replayAssistantTurnFirstLine_ = lineNum;
			if (!replayIsSidechain_)
			{
				if (auto sm = stepIdx in replayStepModels_)
				{
					string stepModel = *sm;
					try
						stepModel = canonicalAgyModelId(stepModel, "");
					catch (Exception) {}
					if (stepModel.length > 0 && stepModel != replayCurrentModel_)
					{
						replayCurrentModel_ = stepModel;
						SessionMetadataEvent metaEv;
						metaEv.model = replayCurrentModel_;
						events ~= TranslatedEvent(toJson(metaEv), null, ts, 0);
					}
				}
			}

			size_t plannerStartLen = events.length;

			string thinking = ("thinking" in j.object && j.object["thinking"].type == JSONType.string)
				? j.object["thinking"].str : "";
			if (thinking.length > 0)
			{
				auto thinkId = prefix ~ anchor ~ ":thinking";
				ItemStartedEvent startEv;
				startEv.item_id = thinkId;
				startEv.item_type = "thinking";
				startEv.text = thinking;
				startEv.is_replay = true;
				if (replayParentToolUseId_.length > 0)
					startEv.parent_tool_use_id = replayParentToolUseId_;
				if (replayIsSidechain_)
					startEv.is_sidechain = true;
				events ~= TranslatedEvent(toJson(startEv), null, ts, 0);

				ItemCompletedEvent compEv;
				compEv.item_id = thinkId;
				events ~= TranslatedEvent(toJson(compEv), null, ts, 0);
			}

			if (content.length > 0)
			{
				auto textId = prefix ~ anchor ~ ":text";
				ItemStartedEvent startEv;
				startEv.item_id = textId;
				startEv.item_type = "text";
				startEv.text = content;
				startEv.is_replay = true;
				if (replayParentToolUseId_.length > 0)
					startEv.parent_tool_use_id = replayParentToolUseId_;
				if (replayIsSidechain_)
					startEv.is_sidechain = true;
				events ~= TranslatedEvent(toJson(startEv), null, ts, 0);

				ItemCompletedEvent compEv;
				compEv.item_id = textId;
				events ~= TranslatedEvent(toJson(compEv), null, ts, 0);
			}

			size_t toolCallCount = 0;
			if ("tool_calls" in j.object && j.object["tool_calls"].type == JSONType.array)
			{
				foreach (tcIdx, tc; j.object["tool_calls"].array)
				{
					if (tc.type != JSONType.object)
						continue;
					string rawName = ("name" in tc.object && tc.object["name"].type == JSONType.string)
						? tc.object["name"].str : "tool";
					string canonName, toolServer, toolSource;
					decomposeAgyToolName(rawName, canonName, toolServer, toolSource);

					JSONFragment inputFrag = extractAgyToolArgsFragment(tc);
					{
						string mcpServer, mcpTool;
						JSONFragment mcpArgs;
						if (agyMcpCallTarget(rawName, inputFrag, mcpServer, mcpTool, mcpArgs))
						{
							canonName = mcpTool;
							toolServer = mcpServer;
							toolSource = "mcp";
							inputFrag = mcpArgs;
						}
					}

					auto toolId = format!"%s%s:tool:%d"(prefix, anchor, tcIdx);
					ItemStartedEvent toolStart;
					toolStart.item_id = toolId;
					toolStart.item_type = "tool_use";
					toolStart.name = canonName;
					toolStart.tool_server = toolServer;
					toolStart.tool_source = toolSource;
					toolStart.input = inputFrag;
					toolStart.is_replay = true;
					if (replayParentToolUseId_.length > 0)
						toolStart.parent_tool_use_id = replayParentToolUseId_;
					if (replayIsSidechain_)
						toolStart.is_sidechain = true;
					events ~= TranslatedEvent(toJson(toolStart), null, ts, 0);

					ItemCompletedEvent toolComp;
					toolComp.item_id = toolId;
					toolComp.input = inputFrag;
					events ~= TranslatedEvent(toJson(toolComp), null, ts, 0);

					replayPendingTools_ ~= PendingReplayTool(toolId, rawName, canonName);
					toolCallCount++;
				}
			}

			// close every non-empty planner step immediately so multi-tool turns render as
			// discrete chronological messages; subsequent generic results attach via item_id
			if (events.length > plannerStartLen)
			{
				TurnStopEvent stopEv;
				if (!replayIsSidechain_ && replayCurrentModel_.length > 0)
					stopEv.model = replayCurrentModel_;
				if (!replayIsSidechain_ && toolCallCount == 0)
				{
					stopEv.uuid = anchor;
					if (replayTurnSpanHandler_ !is null && replayAssistantTurnFirstLine_ > 0 && lineNum > 0)
						replayTurnSpanHandler_(replayAssistantTurnFirstLine_, lineNum);
				}
				if (replayParentToolUseId_.length > 0)
					stopEv.parent_tool_use_id = replayParentToolUseId_;
				if (replayIsSidechain_)
					stopEv.is_sidechain = true;
				events ~= TranslatedEvent(toJson(stopEv),
					replayIsSidechain_ ? null : line, ts, replayIsSidechain_ ? 0 : lineNum);
				replayTurnOpen_ = false;
			}
			return events;
		}

		if (typ == "GENERIC")
		{
			PendingReplayTool matched;
			if (replayPendingTools_.length > 0)
			{
				matched = replayPendingTools_[0];
				replayPendingTools_ = replayPendingTools_[1 .. $];
			}
			else
			{
				auto synthId = prefix ~ anchor ~ ":tool:0";
				matched = PendingReplayTool(synthId, "tool", "tool");
				ItemStartedEvent toolStart;
				toolStart.item_id = synthId;
				toolStart.item_type = "tool_use";
				toolStart.name = "tool";
				toolStart.input = JSONFragment("{}");
				toolStart.is_replay = true;
				if (replayParentToolUseId_.length > 0)
					toolStart.parent_tool_use_id = replayParentToolUseId_;
				if (replayIsSidechain_)
					toolStart.is_sidechain = true;
				events ~= TranslatedEvent(toJson(toolStart), null, ts, 0);

				ItemCompletedEvent toolComp;
				toolComp.item_id = synthId;
				events ~= TranslatedEvent(toJson(toolComp), null, ts, 0);
			}

			bool hasExitCode = false;
			int exitCode = 0;
			auto cleanOut = stripAgyToolOutputHeader(content, matched.rawToolName, hasExitCode, exitCode);
			bool isErr = (status == "ERROR") || (hasExitCode && exitCode != 0);

			string bgId = matched.rawToolName == "run_command"
				? extractAgyBackgroundTaskId(cleanOut)
				: null;
			if (bgId.length > 0)
				replayBgTaskItemIds_[bgId] = matched.itemId;

			ItemResultEvent resEv;
			resEv.item_id = matched.itemId;
			resEv.content = JSONFragment(toJson(cleanOut));
			if (isErr)
				resEv.is_error = true;
			resEv.tool_result = buildAgyCommandToolResult(hasExitCode, exitCode, bgId);

			events ~= TranslatedEvent(toJson(resEv),
				replayIsSidechain_ ? null : line, ts, replayIsSidechain_ ? 0 : lineNum);

			if (matched.rawToolName == "invoke_subagent")
			{
				lastSubagentToolItemId_ = matched.itemId;
				lastSubagentToolOutput_ = cleanOut;
			}
			return events;
		}

		if (typ == "CHECKPOINT")
		{
			SessionCompactedEvent compEv;
			compEv.compact_metadata.trigger = "checkpoint";
			events ~= TranslatedEvent(toJson(compEv),
				replayIsSidechain_ ? null : line, ts, replayIsSidechain_ ? 0 : lineNum);

			auto cpBody = stripAgyContextSummaryTags(content);
			if (cpBody.length > 0)
			{
				ContentBlock scb;
				scb.type = "text";
				scb.text = cpBody;
				ItemStartedEvent sumItem;
				sumItem.item_id = prefix ~ anchor ~ ":summary";
				sumItem.item_type = "user_message";
				sumItem.text = cpBody;
				sumItem.content = [scb];
				sumItem.is_replay = true;
				sumItem.is_meta = true;
				sumItem.isCompactSummary = true;
				if (replayParentToolUseId_.length > 0)
					sumItem.parent_tool_use_id = replayParentToolUseId_;
				if (replayIsSidechain_)
					sumItem.is_sidechain = true;
				events ~= TranslatedEvent(toJson(sumItem), null, ts, 0);
			}
			return events;
		}

		if (typ == "SYSTEM_MESSAGE" && content.strip().length > 0)
		{
			auto sysText = content.strip();
			string bgTaskId, bgResultBody;
			if (parseAgyBackgroundTaskCompletion(sysText, bgTaskId, bgResultBody))
			{
				if (auto origItemId = bgTaskId in replayBgTaskItemIds_)
				{
					bool bgHasExitCode = false;
					int bgExitCode = 0;
					auto bgCleanOut = stripAgyToolOutputHeader(bgResultBody, "run_command",
						bgHasExitCode, bgExitCode);
					ItemResultEvent bgResEv;
					bgResEv.item_id = *origItemId;
					bgResEv.content = JSONFragment(toJson(bgCleanOut));
					if (bgHasExitCode && bgExitCode != 0)
						bgResEv.is_error = true;
					bgResEv.tool_result = buildAgyCommandToolResult(bgHasExitCode, bgExitCode, bgTaskId);
					events ~= TranslatedEvent(toJson(bgResEv),
						replayIsSidechain_ ? null : line, ts, replayIsSidechain_ ? 0 : lineNum);
					replayBgTaskItemIds_.remove(bgTaskId);
					return events;
				}
			}
			ContentBlock sysCb;
			sysCb.type = "text";
			sysCb.text = sysText;
			ItemStartedEvent sysEv;
			sysEv.item_id = prefix ~ anchor ~ ":sys";
			sysEv.uuid = prefix ~ anchor ~ ":sys";
			sysEv.item_type = "user_message";
			sysEv.text = sysText;
			sysEv.content = [sysCb];
			sysEv.is_replay = true;
			sysEv.is_meta = true;
			sysEv.is_synthetic = true;
			if (replayParentToolUseId_.length > 0)
				sysEv.parent_tool_use_id = replayParentToolUseId_;
			if (replayIsSidechain_)
				sysEv.is_sidechain = true;
			events ~= TranslatedEvent(toJson(sysEv),
				replayIsSidechain_ ? null : line, ts, replayIsSidechain_ ? 0 : lineNum);
			return events;
		}

		return events;
	}

	TranslatedEvent[] translateNestedHistory(string line, string jsonlPath)
	{
		if (lastSubagentToolItemId_.length == 0 || jsonlPath.length == 0)
			return [];

		auto parentToolId = lastSubagentToolItemId_;
		auto toolOutput = lastSubagentToolOutput_;
		lastSubagentToolItemId_ = null;
		lastSubagentToolOutput_ = null;

		auto subCid = extractUuidCandidate(toolOutput);
		if (subCid.length == 0)
			return [];

		// jsonlPath is <brainDir>/<cid>/.system_generated/logs/transcript*.jsonl
		auto brainDir = dirName(dirName(dirName(dirName(jsonlPath))));
		auto subPath = buildPath(brainDir, subCid, ".system_generated", "logs", "transcript_full.jsonl");
		if (!exists(subPath))
		{
			subPath = buildPath(brainDir, subCid, ".system_generated", "logs", "transcript.jsonl");
			if (!exists(subPath))
				return [];
		}

		TranslatedEvent[] nested;
		try
		{
			auto child = new AgyAgent();
			child.replayInitEmitted_ = true;
			child.replayParentToolUseId_ = parentToolId;
			child.replayIsSidechain_ = true;

			auto f = File(subPath, "r");
			int subLineNum = 0;
			foreach (rawSubLine; f.byLine)
			{
				subLineNum++;
				auto subStr = cast(string) rawSubLine.idup;
				nested ~= child.translateHistoryLine(subStr, subLineNum);
			}
			if (child.replayTurnOpen_)
			{
				TurnStopEvent stopEv;
				stopEv.parent_tool_use_id = parentToolId;
				stopEv.is_sidechain = true;
				nested ~= TranslatedEvent(toJson(stopEv), null, AbsTime.init, 0);
			}
		}
		catch (Exception e)
			tracef("agy translateNestedHistory(%s): %s", subCid, e.msg);

		return nested;
	}

	bool[int] inactiveHistoryLines(string content, string path = null)
	{
		return null;
	}

	PersistedHistoryBoundary[] extractPersistedHistoryBoundaries(string content, int lineOffset = 0)
	{
		PersistedHistoryBoundary[] boundaries;
		int lineIdx = 0;
		foreach (rawLine; content.lineSplitter)
		{
			lineIdx++;
			auto trimmed = rawLine.strip();
			if (trimmed.length == 0)
				continue;

			JSONValue j;
			try
				j = parseJSON(trimmed);
			catch (Exception)
				continue;

			if (j.type != JSONType.object || "step_index" !in j.object || "type" !in j.object)
				continue;
			auto idxVal = j.object["step_index"];
			if (idxVal.type != JSONType.integer && idxVal.type != JSONType.uinteger)
				continue;
			int stepIdx = cast(int) idxVal.integer;
			string anchor = format!"step:%d"(stepIdx);
			string typ = j.object["type"].type == JSONType.string ? j.object["type"].str : "";

			if (typ == "USER_INPUT")
			{
				string src = ("source" in j.object && j.object["source"].type == JSONType.string)
					? j.object["source"].str : "";
				string body = ("content" in j.object && j.object["content"].type == JSONType.string)
					? j.object["content"].str : "";
				if (isCanonicalAgyUserInput(src, body))
				{
					boundaries ~= PersistedHistoryBoundary(
						anchor,
						PersistedHistoryBoundaryKind.user,
						null,
						lineOffset + lineIdx);
				}
			}
			else if (typ == "PLANNER_RESPONSE")
			{
				if (isTurnClosingAgyPlannerResponse(j))
				{
					boundaries ~= PersistedHistoryBoundary(
						anchor,
						PersistedHistoryBoundaryKind.agent_turn,
						null,
						lineOffset + lineIdx);
				}
			}
		}
		return boundaries;
	}

	bool forkIdMatchesLine(string line, int lineNum, string forkId)
	{
		if (forkId.startsWith("line:"))
		{
			try
				return forkId["line:".length .. $].to!int == lineNum;
			catch (Exception)
				return false;
		}

		int targetStep;
		if (!parseAgyStepAnchor(forkId, targetStep))
			return false;

		auto trimmed = line.strip();
		if (trimmed.length == 0)
			return false;
		try
		{
			auto j = parseJSON(trimmed);
			if (j.type != JSONType.object || "step_index" !in j.object)
				return false;
			auto idxVal = j.object["step_index"];
			if (idxVal.type != JSONType.integer && idxVal.type != JSONType.uinteger)
				return false;
			return cast(int) idxVal.integer == targetStep;
		}
		catch (Exception)
			return false;
	}

	bool isForkableLine(string line)
	{
		auto trimmed = line.strip();
		if (trimmed.length == 0)
			return false;
		try
		{
			auto j = parseJSON(trimmed);
			if (j.type != JSONType.object || "type" !in j.object || j.object["type"].type != JSONType.string)
				return false;
			auto typ = j.object["type"].str;
			if (typ == "USER_INPUT")
			{
				string src = ("source" in j.object && j.object["source"].type == JSONType.string)
					? j.object["source"].str : "";
				string body = ("content" in j.object && j.object["content"].type == JSONType.string)
					? j.object["content"].str : "";
				return isCanonicalAgyUserInput(src, body);
			}
			if (typ == "PLANNER_RESPONSE")
				return isTurnClosingAgyPlannerResponse(j);
		}
		catch (Exception) {}
		return false;
	}

	// agy transcript lines carry no session id field; the conversation id only
	// appears inside paths under brain/<id>/ (truncated tool outputs, artifacts),
	// which exist only under the source id, and the forked store keeps them as
	// well, so the forked transcript keeps them unchanged
	string rewriteSessionId(string line, string oldId, string newId)
	{
		return line;
	}

	TranslatedEvent[] translateLiveEvent(string rawLine)
	{
		return [];
	}

	// task_runner invokes isTurnResult on ev.translated rather than raw stdout
	bool isTurnResult(string rawLine)
	{
		return rawLine.canFind(`"type":"turn/result"`);
	}

	bool isUserMessageLine(string rawLine)
	{
		if (!rawLine.canFind(`"USER_INPUT"`))
			return false;
		try
		{
			auto j = parseJSON(rawLine.strip());
			if (j.type != JSONType.object || "type" !in j.object || j.object["type"].type != JSONType.string)
				return false;
			if (j.object["type"].str != "USER_INPUT")
				return false;
			string src = ("source" in j.object && j.object["source"].type == JSONType.string)
				? j.object["source"].str : "";
			string body = ("content" in j.object && j.object["content"].type == JSONType.string)
				? j.object["content"].str : "";
			return isCanonicalAgyUserInput(src, body);
		}
		catch (Exception)
			return false;
	}

	bool isAssistantMessageLine(string rawLine)
	{
		return rawLine.canFind(`"type":"PLANNER_RESPONSE"`);
	}

	string extractResultText(string line)
	{
		@JSONPartial static struct ResultProbe { string type; string result; }
		auto probe = translatedEventAs!ResultProbe(line);
		return probe.type == "turn/result" || probe.type == "result" ? probe.result : "";
	}

	string extractAssistantText(string line)
	{
		@JSONPartial static struct ItemStartedProbe { string type; string item_type; string text; }
		auto probe = translatedEventAs!ItemStartedProbe(line);
		return probe.type == "item/started" && probe.item_type == "text" && probe.text.length > 0
			? probe.text : "";
	}

	string extractUserText(string line)
	{
		if (line.canFind(`"item/started"`))
		{
			@JSONPartial
			static struct ItemProbe
			{
				string type;
				@JSONOptional string item_type;
				@JSONOptional string text;
				@JSONOptional bool is_meta;
			}
			try
			{
				auto probe = jsonParse!ItemProbe(line);
				if (probe.type == "item/started" && probe.item_type == "user_message" && !probe.is_meta)
					return probe.text;
			}
			catch (Exception) {}
			return "";
		}

		if (!line.canFind(`"USER_INPUT"`))
			return "";
		try
		{
			auto j = parseJSON(line.strip());
			if (j.type != JSONType.object || "type" !in j.object
				|| j.object["type"].type != JSONType.string
				|| j.object["type"].str != "USER_INPUT")
				return "";
			string src = ("source" in j.object && j.object["source"].type == JSONType.string)
				? j.object["source"].str : "";
			string body = ("content" in j.object && j.object["content"].type == JSONType.string)
				? j.object["content"].str : "";
			if (!isCanonicalAgyUserInput(src, body))
				return "";
			return stripAgyUserInputTags(body);
		}
		catch (Exception)
			return "";
	}

	InterruptedToolCallRepair repairInterruptedToolCall(string[] lines, string toolName,
		string resultText)
	{
		// normalize claude-style `mcp__cydo__SwitchMode` to agy-style `mcp_cydo_SwitchMode`,
		// and remember the target to match lazily loaded `call_mcp_tool` calls
		string altName = toolName;
		string wantServer, wantTool;
		if (toolName.startsWith("mcp__"))
		{
			string canon, srv, src;
			decomposeToolName(toolName, canon, srv, src);
			if (srv.length > 0 && canon.length > 0)
			{
				altName = format!"mcp_%s_%s"(srv, canon);
				wantServer = srv;
				wantTool = canon;
			}
		}

		ptrdiff_t plannerIdx = -1;
		size_t toolOffset = 0;
		for (ptrdiff_t i = cast(ptrdiff_t) lines.length - 1; i >= 0; i--)
		{
			JSONValue j;
			try
				j = parseJSON(lines[i].strip());
			catch (Exception)
				continue;
			if (j.type != JSONType.object || "type" !in j.object
				|| j.object["type"].type != JSONType.string
				|| j.object["type"].str != "PLANNER_RESPONSE")
				continue;
			if ("tool_calls" !in j.object || j.object["tool_calls"].type != JSONType.array)
				continue;
			foreach (k, tc; j.object["tool_calls"].array)
			{
				if (tc.type != JSONType.object || "name" !in tc.object
					|| tc.object["name"].type != JSONType.string)
					continue;
				auto n = tc.object["name"].str;
				bool viaLazyMcp;
				if (n == "call_mcp_tool" && wantServer.length > 0)
				{
					string callServer, callTool;
					JSONFragment callArgs;
					viaLazyMcp = agyMcpCallTarget(n, extractAgyToolArgsFragment(tc),
						callServer, callTool, callArgs)
						&& callServer == wantServer && callTool == wantTool;
				}
				if (n == toolName || n == altName || viaLazyMcp)
				{
					plannerIdx = i;
					toolOffset = k;
					break;
				}
			}
			if (plannerIdx >= 0)
				break;
		}
		if (plannerIdx < 0)
			return null;

		size_t genericSeen = 0;
		ptrdiff_t targetGenericIdx = -1;
		for (ptrdiff_t i = plannerIdx + 1; i < cast(ptrdiff_t) lines.length; i++)
		{
			JSONValue j;
			try
				j = parseJSON(lines[i].strip());
			catch (Exception)
				continue;
			if (j.type != JSONType.object || "type" !in j.object
				|| j.object["type"].type != JSONType.string)
				continue;
			auto typ = j.object["type"].str;
			if (typ == "PLANNER_RESPONSE" || typ == "USER_INPUT")
				break;
			if (typ == "GENERIC")
			{
				if (genericSeen == toolOffset)
				{
					targetGenericIdx = i;
					break;
				}
				genericSeen++;
			}
		}

		string[] repaired = lines.dup;
		if (targetGenericIdx >= 0)
		{
			try
			{
				auto j = parseJSON(repaired[targetGenericIdx].strip());
				j.object["status"] = JSONValue("DONE");
				j.object["content"] = JSONValue(resultText);
				// agy resumes from its own store, which still holds the call as
				// interrupted; the mark tells the next session to hand the model this
				// result with its first message (see AgySession.interruptedResultNote)
				j.object[agyRepairedResultMark] = JSONValue(true);
				repaired[targetGenericIdx] = j.toString();
				return new InterruptedToolCallRepair(repaired, null);
			}
			catch (Exception)
				return null;
		}
		return null;
	}

	string replaceUserMessageLine(string line, string newContent)
	{
		auto j = parseJSON(line);
		enforce(j.type == JSONType.object && "type" in j.object
			&& j.object["type"].type == JSONType.string && j.object["type"].str == "USER_INPUT"
			&& "content" in j.object && j.object["content"].type == JSONType.string,
			"Antigravity message edit target is not a USER_INPUT step");
		j.object["content"] = JSONValue(replaceAgyUserRequestText(j.object["content"].str, newContent));
		return j.toString();
	}

	@property bool hasCompanionHistory() { return true; }

	// fork, undo, and message edit rewrite transcript_full.jsonl through the generic
	// JSONL path first; these bring agy's own store (which agy resumes from) and
	// the transcript copies agy keeps beside it into line with the result. Every
	// rewrite is computed (and the transcripts validated) before the store is
	// touched; the files are written while the store's snapshot is still kept, so
	// a failure anywhere puts the store, both transcripts and their chunk mirrors
	// back as they were and throws
	void forkCompanionHistory(const ref NativeHistoryProfile profile,
		string sourceSessionId, string destSessionId, string afterForkId)
	{
		enforce(profile.root.length > 0, "Antigravity fork requires a native history profile");
		requireConversationId(destSessionId);
		auto agyRoot = buildPath(profile.root, "antigravity-cli");
		auto destFull = transcriptFullPath(profile.root, destSessionId);
		// the fork's brain dir is new and holds only what cydo writes here and the
		// transcript the generic fork wrote, so a failed fork removes all of it
		auto destBrain = buildPath(agyRoot, "brain", destSessionId);
		scope (failure)
		{
			try
				if (exists(destBrain) && isDir(destBrain) && !isSymlink(destBrain))
					rmdirRecurse(destBrain);
			catch (Exception e)
				warningf("agy: could not remove the failed fork's %s: %s", destBrain, e.msg);
		}

		auto maxKeptStep = transcriptMaxStep(readText(destFull));
		int anchorStep;
		if (parseAgyStepAnchor(afterForkId, anchorStep) && anchorStep != maxKeptStep)
			throw new AgyStoreException(format!"fork point step %d does not end the forked transcript (it ends at step %d)"(
				anchorStep, maxKeptStep));
		auto srcCompact = transcriptCompactPath(profile.root, sourceSessionId);
		auto compact = exists(srcCompact) ? transcriptPrefix(readText(srcCompact), maxKeptStep) : "";

		forkAgyStore(agyRoot, sourceSessionId, destSessionId, maxKeptStep);
		scope (failure)
		{
			try
				remove(agyStoreDbPath(agyRoot, destSessionId));
			catch (Exception e)
				warningf("agy: could not remove the failed fork's store: %s", e.msg);
		}

		writeAgyTranscript(transcriptCompactPath(profile.root, destSessionId), compact);
		rebuildTranscriptChunks(destFull);
	}

	void truncateCompanionHistory(const ref NativeHistoryProfile profile,
		string sessionId, string afterForkId, bool excludeMatch, string transcriptBefore)
	{
		enforce(profile.root.length > 0, "Antigravity undo requires a native history profile");
		auto rewrittenPath = historyPath(sessionId, profile);
		// until the file writes start (they put everything back themselves), any failure
		// leaves the store untouched, so only the generic rewrite needs undoing
		bool fileWritesStarted;
		scope (failure)
			if (!fileWritesStarted)
				putTranscriptBack(rewrittenPath, transcriptBefore);
		auto fullPath = transcriptFullPath(profile.root, sessionId);
		auto transcriptEnd = exists(fullPath) ? transcriptMaxStep(readText(fullPath)) : -1;

		// a step anchor names the cut exactly; any other anchor was resolved by the
		// generic truncation, so the store follows wherever the transcript now ends
		int maxKeptStep = transcriptEnd;
		int anchorStep;
		if (parseAgyStepAnchor(afterForkId, anchorStep))
		{
			maxKeptStep = excludeMatch ? anchorStep - 1 : anchorStep;
			if (transcriptEnd > maxKeptStep)
				throw new AgyStoreException(format!"undo point step %d leaves the transcript ending at step %d"(
					anchorStep, transcriptEnd));
		}

		auto compactPath = transcriptCompactPath(profile.root, sessionId);
		auto compactBefore = exists(compactPath) ? readText(compactPath) : null;
		auto compactAfter = compactBefore !is null ? transcriptPrefix(compactBefore, maxKeptStep) : null;

		truncateAgyStore(buildPath(profile.root, "antigravity-cli"), sessionId, maxKeptStep, () {
			fileWritesStarted = true;
			writeCompanionTranscripts(rewrittenPath, transcriptBefore, compactPath, compactBefore, compactAfter);
		});
	}

	void editCompanionHistoryMessage(const ref NativeHistoryProfile profile,
		string sessionId, string targetUuid, string newContent, string transcriptBefore)
	{
		enforce(profile.root.length > 0, "Antigravity message edit requires a native history profile");
		auto rewrittenPath = historyPath(sessionId, profile);
		// as in truncateCompanionHistory
		bool fileWritesStarted;
		scope (failure)
			if (!fileWritesStarted)
				putTranscriptBack(rewrittenPath, transcriptBefore);
		int stepIdx;
		if (!parseAgyStepAnchor(targetUuid, stepIdx))
			throw new AgyStoreException(format!"%s does not name an Antigravity step"(targetUuid));

		auto compactPath = transcriptCompactPath(profile.root, sessionId);
		auto compactBefore = exists(compactPath) ? readText(compactPath) : null;
		string compactAfter;
		if (compactBefore !is null)
			compactAfter = editTranscriptStep(compactBefore, stepIdx,
				(string line) => replaceUserMessageLine(line, newContent));

		editAgyUserInput(buildPath(profile.root, "antigravity-cli"), sessionId, stepIdx, newContent, () {
			fileWritesStarted = true;
			writeCompanionTranscripts(rewrittenPath, transcriptBefore, compactPath, compactBefore, compactAfter);
		});
	}

	// undo the generic transcript rewrite when the companion write failed before
	// touching anything else; a failure here is logged, since the caller is already
	// reporting the original one
	private static void putTranscriptBack(string path, string before) nothrow
	{
		if (path is null || before is null)
			return;
		try
			writeAgyTranscript(path, before);
		catch (Exception e)
		{
			try warningf("agy: could not put %s back after a failed store write: %s", path, e.msg);
			catch (Exception) {}
		}
	}

	// write the compact transcript's new content (null: leave it) and rebuild the
	// chunk mirror of the transcript the generic rewrite changed (`rewrittenPath`,
	// normally transcript_full.jsonl); on failure put both transcripts and their
	// mirrors back before rethrowing, so the caller's store restore leaves
	// everything as it was. The rewritten transcript is restored last, since it
	// may be the compact one itself
	private static void writeCompanionTranscripts(string rewrittenPath, string rewrittenBefore,
		string compactPath, string compactBefore, string compactAfter)
	{
		try
		{
			if (compactAfter !is null)
				writeAgyTranscript(compactPath, compactAfter);
			rebuildTranscriptChunks(rewrittenPath);
		}
		catch (Exception e)
		{
			string[] restoreErrors;
			if (compactBefore !is null && compactAfter !is null)
			{
				try
					writeAgyTranscript(compactPath, compactBefore);
				catch (Exception re)
					restoreErrors ~= compactPath ~ ": " ~ re.msg;
			}
			if (rewrittenBefore !is null)
			{
				try
					writeAgyTranscript(rewrittenPath, rewrittenBefore);
				catch (Exception re)
					restoreErrors ~= rewrittenPath ~ ": " ~ re.msg;
			}
			if (restoreErrors.length > 0)
				throw new AgyStoreException(format!"%s; putting the transcripts back also failed (%-(%s; %))"(
					e.msg, restoreErrors));
			throw e;
		}
	}

	string persistedSessionModel(string sessionId, const ref NativeHistoryProfile profile)
	{
		if (profile.driver != AgentDriver.agy || profile.root.length == 0 || sessionId.length == 0)
			return "";
		return readPersistedAgyModel(profile.root, sessionId);
	}

	// a one-shot completion is not a conversation the user should ever see, so its
	// store and brain dir go once it has answered; the shared summaries db is left
	// to agy (discovery skips summary rows whose transcript is gone)
	private static void deleteEphemeralTrajectory(string profileRoot, string convId) nothrow
	{
		if (profileRoot.length == 0)
			return;
		try
		{
			requireConversationId(convId);
			auto dbFile = conversationDbPath(profileRoot, convId);
			foreach (suffix; ["", "-wal", "-shm", "-journal"])
			{
				auto file = dbFile ~ suffix;
				if (exists(file) && isFile(file) && !isSymlink(file))
					remove(file);
			}
			auto brainConvDir = buildPath(profileRoot, "antigravity-cli", "brain", convId);
			if (exists(brainConvDir) && isDir(brainConvDir) && !isSymlink(brainConvDir))
				rmdirRecurse(brainConvDir);
		}
		catch (Exception e)
		{
			try warningf("agy: could not delete one-shot conversation %s: %s", convId, e.msg);
			catch (Exception) {}
		}
	}

	Promise!string completeOneShot(string prompt, string modelClass,
		ProcessLaunch launch)
	{
		auto promise = new Promise!string;
		auto agyBin = launch.executablePath.length > 0
			? launch.executablePath
			: executableName(launch.sandbox.env);

		string profileRoot = launch.nativeHistoryProfile.root;
		if (profileRoot.length == 0)
		{
			auto envDir = environment.get("ANTIGRAVITY_GEMINI_DIR", "");
			profileRoot = envDir.length > 0 ? envDir : buildPath(expandTilde("~"), ".gemini");
		}

		string wrapperDir;
		try
		{
			SessionConfig emptyCfg;
			wrapperDir = prepareAgyWrapperDir(profileRoot, "oneshot", 0, emptyCfg, false);
			liveOneShotWrapperDirs[wrapperDir] = true;
		}
		catch (Exception e)
		{
			promise.reject(new Exception("failed to prepare agy wrapper dir: " ~ e.msg));
			return promise;
		}

		auto spec = resolveModelSpec(modelClass);
		string model = spec.model;
		if (model.length > 0)
		{
			auto maybeAlias = resolveModelSpec(model);
			if (maybeAlias.model.length > 0)
				model = maybeAlias.model;
		}

		string normModel, normEffort;
		normalizeAgyModelAndEffort(model, spec.effort, normModel, normEffort);

		string[] agyArgs = [
			agyBin,
			"-p", prompt,
			"--output-format", "json",
			"--dangerously-skip-permissions",
			"--disable-slash-commands",
			"--settings", AgySession.buildSettingsJson(contextWindow),
			"--gemini_dir", wrapperDir,
		];
		if (normModel.length > 0)
			agyArgs ~= ["--model", normModel];
		if (normEffort.length > 0)
			agyArgs ~= ["--effort", normEffort];

		string[string] fallbackEnv = [
			"PATH": environment.get("PATH", ""),
			"HOME": environment.get("HOME", ""),
		];
		auto procEnv = launch.wrapperPrefix is null ? fallbackEnv : null;

		AgentProcess proc;
		try
			proc = new AgentProcess(SandboxInitLaunch(launch.wrapperPrefix, agyArgs, launch.bwrapIndex),
				procEnv, noStdin: true, mode: FramingMode.raw, logName: "agy-oneshot");
		catch (Exception e)
		{
			liveOneShotWrapperDirs.remove(wrapperDir);
			cleanupWrapperDir(wrapperDir);
			errorf("completeOneShot: failed to spawn agy: %s", e.msg);
			promise.reject(new Exception("failed to spawn agy: " ~ e.msg));
			return promise;
		}

		string stdoutText;
		string stderrText;

		proc.onStdoutLine = (string chunk) {
			stdoutText ~= chunk;
		};

		proc.onStderrLine = (string line) {
			stderrText ~= line ~ "\n";
		};

		proc.onExit = (int status) {
			liveOneShotWrapperDirs.remove(wrapperDir);
			cleanupWrapperDir(wrapperDir);

			string convId;
			string extractedResponse;
			bool parsedJson = false;
			try
			{
				auto trimmedOut = stdoutText.strip();
				auto braceStart = trimmedOut.indexOf('{');
				if (braceStart >= 0)
				{
					auto j = parseJSON(trimmedOut[braceStart .. $]);
					if (j.type == JSONType.object)
					{
						parsedJson = true;
						if ("conversation_id" in j.object
							&& j.object["conversation_id"].type == JSONType.string)
							convId = j.object["conversation_id"].str;
						if ("response" in j.object
							&& j.object["response"].type == JSONType.string)
							extractedResponse = j.object["response"].str;
					}
				}
			}
			catch (Exception) {}

			if (convId.length > 0)
				deleteEphemeralTrajectory(profileRoot, convId);

			if (status != 0)
			{
				auto msg = "agy exited with status " ~ status.to!string;
				auto details = stderrText.strip();
				if (details.length > 0)
					msg ~= ": " ~ details;
				promise.reject(new Exception(msg));
			}
			else
			{
				promise.fulfill(parsedJson ? extractedResponse.strip() : stdoutText.strip());
			}
		};

		return promise;
	}
}

struct AgyQuotaGroup
{
	bool found;
	double fiveHourUtilization = double.nan;
	long fiveHourReset;
	double weeklyUtilization = double.nan;
	long weeklyReset;
}

struct AgyQuotaSnapshot
{
	AgyQuotaGroup gemini;
	AgyQuotaGroup thirdParty;
}

private long parseAgyResetEpoch(string iso) nothrow
{
	import std.datetime.systime : SysTime;
	if (iso.length == 0)
		return 0;
	try
		return SysTime.fromISOExtString(iso).toUnixTime;
	catch (Exception)
		return 0;
}

// parse structured output from `agy -p "/usage" --output-format json`
AgyQuotaSnapshot parseAgyUsageOutput(string rawOutput) nothrow
{
	AgyQuotaSnapshot snap;
	if (rawOutput.length == 0)
		return snap;

	try
	{
		auto trimmed = rawOutput.strip();
		auto braceIdx = trimmed.indexOf('{');
		if (braceIdx < 0)
			return snap;
		auto root = parseJSON(trimmed[braceIdx .. $]);
		if (root.type != JSONType.object || "command" !in root.object)
			return snap;
		auto cmd = root.object["command"];
		if (cmd.type != JSONType.object || "data" !in cmd.object)
			return snap;
		auto data = cmd.object["data"];
		if (data.type != JSONType.object || "groups" !in data.object
			|| data.object["groups"].type != JSONType.array)
			return snap;

		foreach (grp; data.object["groups"].array)
		{
			if (grp.type != JSONType.object || "buckets" !in grp.object
				|| grp.object["buckets"].type != JSONType.array)
				continue;
			string grpName = ("name" in grp.object && grp.object["name"].type == JSONType.string)
				? grp.object["name"].str.toLower() : "";

			foreach (b; grp.object["buckets"].array)
			{
				if (b.type != JSONType.object || "remaining_fraction" !in b.object)
					continue;
				auto remVal = b.object["remaining_fraction"];
				double rem = double.nan;
				if (remVal.type == JSONType.float_)
					rem = remVal.floating;
				else if (remVal.type == JSONType.integer)
					rem = cast(double) remVal.integer;
				else if (remVal.type == JSONType.uinteger)
					rem = cast(double) remVal.uinteger;
				if (rem != rem) // NaN
					continue;
				if (rem < 0.0) rem = 0.0;
				if (rem > 1.0) rem = 1.0;
				double usedPct = (1.0 - rem) * 100.0;

				string id = ("id" in b.object && b.object["id"].type == JSONType.string)
					? b.object["id"].str : "";
				string win = ("window" in b.object && b.object["window"].type == JSONType.string)
					? b.object["window"].str : "";
				string resetIso = ("reset_time" in b.object && b.object["reset_time"].type == JSONType.string)
					? b.object["reset_time"].str : "";
				long resetEpoch = parseAgyResetEpoch(resetIso);

				bool isThirdParty = id.startsWith("3p-") || grpName.canFind("claude") || grpName.canFind("gpt");
				bool isGemini = id.startsWith("gemini-") || grpName.canFind("gemini");
				if (!isThirdParty && !isGemini)
					continue;

				ref AgyQuotaGroup target = isThirdParty ? snap.thirdParty : snap.gemini;
				if (win == "5h" || id.endsWith("-5h"))
				{
					target.found = true;
					target.fiveHourUtilization = usedPct;
					target.fiveHourReset = resetEpoch;
				}
				else if (win == "weekly" || id.endsWith("-weekly"))
				{
					target.found = true;
					target.weeklyUtilization = usedPct;
					target.weeklyReset = resetEpoch;
				}
			}
		}
	}
	catch (Exception) {}

	return snap;
}

// agy rejects --model slugs whose baked-in effort suffix conflicts with --effort,
// so resolve shorthand aliases and strip suffixes whenever an explicit effort is passed
void normalizeAgyModelAndEffort(string rawModel, string rawEffort,
	out string outModel, out string outEffort) pure @safe
{
	switch (rawModel.strip().toLower())
	{
		case "argon":  outModel = "gemini-4-argon"; break;
		case "best":   outModel = "gemini-4-argon-high"; break;
		case "flash":  outModel = "gemini-3.8-flash"; break;
		case "opus":   outModel = "claude-opus-5-5"; break;
		case "sonnet": outModel = "claude-sonnet-5-5"; break;
		default:       outModel = rawModel; break;
	}
	outEffort = rawEffort.toLower().strip();
	if (outEffort.length == 0)
		return;

	if (outEffort == "xhigh" || outEffort == "max")
		outEffort = "high";

	foreach (suffix; ["-xhigh", "-high", "-medium", "-low", "-max"])
	{
		if (outModel.length > suffix.length && outModel.endsWith(suffix))
		{
			outModel = outModel[0 .. $ - suffix.length];
			break;
		}
	}

	if (outModel.startsWith("gpt-oss-120b"))
		outEffort = "medium";
}

/// Transcript field cydo adds to a tool result step it filled in for an
/// interrupted call; agy itself never writes it.
enum agyRepairedResultMark = "cydo_repaired_result";

/// The result cydo filled in for an interrupted tool call at the end of a
/// transcript, worded for the model, when no user input followed it (so the
/// model has not been told); null otherwise.
string agyInterruptedResultNote(string transcript)
{
	string pending;
	foreach (line; transcript.lineSplitter)
	{
		if (line.canFind(`"type":"USER_INPUT"`))
			pending = null;
		else if (line.canFind(`"` ~ agyRepairedResultMark ~ `":true`))
		{
			auto j = parseJSON(line.strip());
			auto content = "content" in j.object;
			enforce(content !is null && content.type == JSONType.string,
				"repaired Antigravity tool result has no content");
			pending = content.str;
		}
	}
	if (pending is null)
		return null;
	return "<cydo_interrupted_tool_result>\nThe previous session ended while a tool call was in flight; "
		~ "it completed with this result:\n" ~ pending ~ "\n</cydo_interrupted_tool_result>";
}

private struct AgyWireUserMessage
{
	string content;
}

private struct AgyWireUserInput
{
	string event = "user";
	AgyWireUserMessage message;
}

class AgySession : AgentSession
{
	private static struct ExpectedUserMessage
	{
		string correlationId;
		bool isContextBootstrap;
		bool isSteering;
		/// queued for the PreInvocation hook rather than written to stdin; the
		/// hook's injection shows up as a SYSTEM_SDK echo, stdin input as a
		/// user_input step, and each is matched against its own kind
		bool viaHook;
		string wireContent;
		string displayText;
		ContentBlock[] displayBlocks;
	}

	private static struct HeldMessage
	{
		const(ContentBlock)[] content;
		string correlationId;
		bool isContextBootstrap;
		string nativeSubmissionUuid;
		MessageSource source;
		Promise!AgentSubmissionReceipt receipt;
	}

	private AgentProcess process;
	private string executablePath_;
	private string[] wrapperPrefix_;
	private Nullable!size_t bwrapIndex_;
	private SessionConfig sessionConfig_;
	private string contextWindow_ = "900K";
	private string profileRoot_;
	private string wrapperDir_;
	private string resumeSessionId_;
	private string nativeSessionId_;
	private string agentName_;
	private string configuredModel_;
	private string currentModel_;

	@property string startupFailure() { return null; }
	@property TranslatedEvent startupFailureReport() { return TranslatedEvent.init; }
	@property Nullable!ExecFailure execFailure()
	{
		return process !is null ? process.execFailure : Nullable!ExecFailure.init;
	}
	@property void onToolCallsAbandoned(void delegate() dg) {}
	@property bool toolCallsSurviveStdinClose() { return true; }
	@property const(BackgroundWork)[] backgroundWork() { return null; }

	private SessionEnding ending_;
	private void delegate() reapedHandler_;
	private void delegate(string sessionId) nativeSessionStartedHandler_;
	private void delegate(string sessionId) historyPathRegistrar_;
	private void delegate(TranslatedEvent) outputHandler_;
	private void delegate(string line) stderrHandler_;
	private void delegate(int status) exitHandler_;

	private Promise!void modelSwitch_;
	private bool switchingModel_;
	private bool modelSwitchChangedModel_;
	private string modelSwitchAnnouncedModel_;
	private HeldMessage[] heldMessages_;

	private ExpectedUserMessage[] expectedUserMessages_;
	private string[] pendingWireInputs_;
	private bool turnInProgress_;
	private bool hasOpenAssistantSegment_;
	private bool closingIntentionally_;
	private bool emittedSessionInit_;
	private bool sawTurnAssistantResponse_;
	private bool sawTurnErrorStep_;
	/// the last stdout line was a result whose stale trajectory error cydo
	/// suppressed, after which agy exits 1; any later stdout line clears it, so
	/// only that exit is ever respawned over
	private bool staleErrorExitExpected_;
	/// input written to stdin after that result, before agy said anything more;
	/// the stale exit can swallow it, so a respawn sends it again
	private string staleTurnWire_;
	private bool[int] emittedUserSteps_;
	private bool[int] emittedThinkingSteps_;
	/// steps whose PLANNER_RESPONSE line the transcript tail has delivered,
	/// thinking or not
	private bool[int] seenPlannerSteps_;
	/// a result held until the transcript tail delivers its last step (agy
	/// flushes the transcript after stdout), with the step and the timer that
	/// bounds the wait
	private string deferredResultLine_;
	private int awaitedPlannerStep_ = -1;
	private TimerTask resultFlushTimer_;
	private bool[int] emittedSystemSteps_;
	private string[string] liveBgTaskItemIds_;
	private ulong tailedTranscriptBytes_;
	/// result of an interrupted tool call that agy's store lacks, handed to the
	/// model with the first message this session writes to stdin
	private string interruptedResultNote_;

	private string activeTextItemId_;
	private int activeTextStepIdx_ = -1;
	private string[int] activeToolItemIds_;
	private string[int] activeToolRawNames_;
	/// full untruncated tool inputs recovered from transcript_full.jsonl
	/// PLANNER_RESPONSE.tool_calls (keyed by execution step index P + 1 + k),
	/// since agy stdout step_update truncates tool_info.CommandLine at 512 chars
	private JSONFragment[int] fullToolInputsByStep_;
	private string[int] emittedToolItemIdsByStep_;
	private bool[int] enrichedToolSteps_;
	private string lastAssistantStepAnchor_;
	private AbsTime lineReceiptTs_;

	static string buildSettingsJson(string contextWindow = "900K")
	{
		JSONValue settings = parseJSON(`{"queuedMessages":"send-immediately"}`);
		auto cw = contextWindow.strip();
		if (cw.length == 0)
			cw = "900K";
		if (cw.toLower() != "default")
			settings.object["contextWindow"] = JSONValue(cw);
		return settings.toString();
	}

	static string[] buildSessionArgs(string executablePath, string resumeSessionId,
		string[] cmdPrefix, string wrapperDir, SessionConfig config,
		string contextWindow = "900K")
	{
		// omit -p because agy treats -p as a one-shot prompt flag rather than headless streaming
		string[] agyArgs = [
			executablePath.length > 0 ? executablePath : "agy",
			"--input-format", "stream-json",
			"--output-format", "stream-json",
			"--dangerously-skip-permissions",
			"--disable-slash-commands",
			"--settings", buildSettingsJson(contextWindow),
		];

		string normModel, normEffort;
		normalizeAgyModelAndEffort(config.model, config.effort, normModel, normEffort);

		if (wrapperDir.length > 0)
			agyArgs ~= ["--gemini_dir", wrapperDir];
		if (resumeSessionId.length > 0)
			agyArgs ~= ["--conversation", resumeSessionId];
		if (normModel.length > 0)
			agyArgs ~= ["--model", normModel];
		if (normEffort.length > 0)
			agyArgs ~= ["--effort", normEffort];

		if (cmdPrefix !is null)
			return cmdPrefix ~ agyArgs;
		return agyArgs;
	}

	this(string executablePath, string resumeSessionId, string[] wrapperPrefix,
		string profileRoot, string wrapperDir, SessionConfig config,
		void delegate(string sessionId) historyPathRegistrar = null,
		string contextWindow = "900K",
		Nullable!size_t bwrapIndex = Nullable!size_t.init)
	{
		executablePath_ = executablePath;
		wrapperPrefix_ = wrapperPrefix;
		bwrapIndex_ = bwrapIndex;
		sessionConfig_ = config;
		if (contextWindow.strip().length > 0)
			contextWindow_ = contextWindow.strip();
		profileRoot_ = profileRoot;
		wrapperDir_ = wrapperDir;
		resumeSessionId_ = resumeSessionId;
		agentName_ = config.agentName;
		configuredModel_ = config.model;
		currentModel_ = config.model;
		historyPathRegistrar_ = historyPathRegistrar;

		if (resumeSessionId.length > 0 && profileRoot.length > 0)
		{
			auto existingPath = AgyAgent.transcriptFullPath(profileRoot, resumeSessionId);
			if (exists(existingPath) && isFile(existingPath))
			{
				auto existing = readText(existingPath);
				tailedTranscriptBytes_ = existing.length;
				try
					interruptedResultNote_ = agyInterruptedResultNote(existing);
				catch (Exception e)
					warningf("agy: cannot read the interrupted tool result of %s: %s", existingPath, e.msg);
			}
		}

		// the task's wrapper dir outlives this session (see prepareAgyWrapperDir)
		spawnUnderlyingProcess();
	}

	private void beginEnding(EndingCause cause, string reason)
	{
		if (ending_.begin(cause))
			ending_.notify(reason);
	}

	private void rejectHeldMessages(Exception failure)
	{
		auto held = heldMessages_;
		heldMessages_ = null;
		foreach (message; held)
			message.receipt.reject(failure);
	}

	private void drainHeldMessages()
	{
		auto held = heldMessages_;
		heldMessages_ = null;
		foreach (message; held)
		{
			sendMessage(message.content, message.correlationId,
				message.isContextBootstrap, message.nativeSubmissionUuid, message.source)
				.then((AgentSubmissionReceipt receipt) {
					message.receipt.fulfill(receipt);
				}, (Exception e) {
					message.receipt.reject(e);
				}).ignoreResult();
		}
	}

	private void spawnUnderlyingProcess()
	{
		auto sid = nativeSessionId_.length > 0 ? nativeSessionId_ : resumeSessionId_;
		auto args = buildSessionArgs(executablePath_, sid, null,
			wrapperDir_, sessionConfig_, contextWindow_);
		auto proc = new AgentProcess(SandboxInitLaunch(wrapperPrefix_, args, bwrapIndex_), logName: "agy");
		process = proc;
		if (reapedHandler_)
			proc.onReaped = reapedHandler_;

		proc.onEnding = (ProcessEnding cause, string reason) {
			if (process !is proc)
				return;
			if (switchingModel_ && !closingIntentionally_)
				return;
			auto knownSid = nativeSessionId_.length > 0 ? nativeSessionId_ : resumeSessionId_;
			if (staleErrorExitExpected_ && !closingIntentionally_
				&& knownSid.length > 0 && wrapperDir_.length > 0)
				return;
			final switch (cause)
			{
				case ProcessEnding.transportLost:
					beginEnding(EndingCause.lost, "lost contact with Antigravity");
					break;
				case ProcessEnding.reaped:
					beginEnding(EndingCause.exited, "Antigravity exited");
					break;
			}
		};

		proc.onStdoutLine = (string line) {
			if (process is proc)
				handleStdoutLine(line);
		};

		proc.onStderrLine = (string line) {
			if (process is proc && stderrHandler_)
				stderrHandler_(line);
		};

		proc.onExit = (int status) {
			if (process !is proc)
				return;
			// a held result belongs before the exit, which may be the one it announces
			flushDeferredResult();

			auto knownSid = nativeSessionId_.length > 0 ? nativeSessionId_ : resumeSessionId_;
			if (switchingModel_)
			{
				switchingModel_ = false;
				auto sw = modelSwitch_;
				modelSwitch_ = null;
				auto announce = modelSwitchChangedModel_;
				auto announcedModel = modelSwitchAnnouncedModel_;
				modelSwitchChangedModel_ = false;
				modelSwitchAnnouncedModel_ = null;
				if (!closingIntentionally_)
				{
					if (knownSid.length > 0)
						resumeSessionId_ = knownSid;
					try
					{
						spawnUnderlyingProcess();
						if (announce && announcedModel.length > 0)
						{
							SessionMetadataEvent meta;
							meta.model = announcedModel;
							emitEvent(TranslatedEvent(toJson(meta), null));
						}
						if (sw !is null)
							sw.fulfill();
						drainHeldMessages();
						return;
					}
					catch (Exception e)
					{
						if (sw !is null)
							sw.reject(e);
						rejectHeldMessages(e);
					}
				}
				else
				{
					auto err = new Exception("Antigravity session ended while switching models");
					if (sw !is null)
						sw.reject(err);
					rejectHeldMessages(err);
				}
			}

			// agy's printmode.failureFromTrajectory slices from initialStepIndex=0 before
			// resumed trajectory hydration finishes, which causes agy to report a stale
			// historical error_message step and exit 1 after a successful turn; respawn
			// in place for exactly that exit (between turns, right after the suppressed
			// result) and report every other exit as it happened
			immutable staleExit = staleErrorExitExpected_ && status != 0 && !closingIntentionally_;
			staleErrorExitExpected_ = false;
			if (staleExit && staleTurnWire_ !is null)
			{
				// agy never answered it; it goes first to the respawned process
				turnInProgress_ = false;
				pendingWireInputs_ = staleTurnWire_ ~ pendingWireInputs_;
			}
			staleTurnWire_ = null;
			if (staleExit && knownSid.length > 0 && wrapperDir_.length > 0)
			{
				resumeSessionId_ = knownSid;
				try
				{
					spawnUnderlyingProcess();
					startNextPendingTurn();
					return;
				}
				catch (Exception e)
					warningf("agy: failed to respawn after stale trajectory error exit: %s", e.msg);
			}

			// the turn itself succeeded; with nothing waiting to be sent, the stale exit is
			// a clean end of the session, otherwise the waiting input is lost and it is not
			int effectiveStatus = staleExit && pendingWireInputs_.length == 0 ? 0 : status;
			wrapperDir_ = null;
			rejectHeldMessages(new Exception("Antigravity exited before the message was sent"));
			beginEnding(EndingCause.exited, "Antigravity exited");
			if (exitHandler_)
				exitHandler_(effectiveStatus);
		};

		proc.onLineHandlerError = (string source, Exception e) {
			if (process is proc)
				reportLineHandlerError(source, e);
		};
	}

	private void reportLineHandlerError(string source, Exception e)
	{
		TaskDiagnosticEvent ev;
		ev.severity = TaskDiagnosticSeverity.error;
		ev.subject = "CyDo error";
		ev.body = "Failed to process agent " ~ source ~ ": " ~ e.msg;
		emitEvent(TranslatedEvent(toJson(ev), null));
	}

	private static string extensionForMediaType(string mediaType)
	{
		switch (mediaType.toLower())
		{
			case "image/jpeg":
			case "image/jpg":  return ".jpg";
			case "image/gif":  return ".gif";
			case "image/webp": return ".webp";
			case "image/svg+xml": return ".svg";
			default:           return ".png";
		}
	}

	private static string sanitizeAttachmentFileName(string raw)
	{
		import std.ascii : isAlphaNum;
		import std.path : baseName;

		auto base = baseName(raw);
		if (base.length == 0 || base == "." || base == "..")
			return "attachment";
		char[] clean;
		clean.reserve(base.length);
		foreach (char c; base)
			clean ~= (isAlphaNum(c) || c == '.' || c == '-' || c == '_') ? c : '_';
		auto res = cast(string) clean;
		return res.length > 0 ? res : "attachment";
	}

	Promise!void setModel(ModelChange change)
	{
		assert(modelSwitch_ is null, "An Antigravity model switch is already pending");
		if (inputClosed || turnInProgress_ || pendingWireInputs_.length > 0)
			return reject!void(new Exception(betweenTurnsRejection));

		string nextModel = !change.model.isNull ? change.model.get : sessionConfig_.model;
		string nextEffort = !change.effort.isNull ? change.effort.get : sessionConfig_.effort;
		sessionConfig_.model = nextModel;
		sessionConfig_.effort = nextEffort;
		auto canonical = canonicalAgyModelId(nextModel, nextEffort);
		if (canonical.length > 0)
		{
			configuredModel_ = canonical;
			currentModel_ = canonical;
		}
		else if (nextModel.length > 0)
		{
			configuredModel_ = nextModel;
			currentModel_ = nextModel;
		}

		switchingModel_ = true;
		modelSwitch_ = new Promise!void;
		modelSwitchChangedModel_ = !change.model.isNull;
		modelSwitchAnnouncedModel_ = canonical.length > 0 ? canonical : nextModel;
		process.closeInput();
		return modelSwitch_;
	}

	Promise!AgentSubmissionReceipt sendMessage(const(ContentBlock)[] content,
		string correlationId = null, bool isContextBootstrap = false,
		string nativeSubmissionUuid = null,
		MessageSource source = MessageSource.harness)
	{
		if (switchingModel_)
		{
			auto receipt = new Promise!AgentSubmissionReceipt;
			heldMessages_ ~= HeldMessage(content, correlationId, isContextBootstrap,
				nativeSubmissionUuid, source, receipt);
			return receipt;
		}
		if (process is null || process.exited || process.inputClosed)
			return reject!AgentSubmissionReceipt(new Exception("Antigravity process is not running"));

		try
		{
			string[] fileMentions;
			ContentBlock[] displayBlocks;

			foreach (ref block; content)
			{
				if (block.type == "image" && block.data.length > 0)
				{
					displayBlocks ~= block;
					if (profileRoot_.length > 0)
					{
						auto mediaDir = buildPath(profileRoot_, "cydo-media");
						mkdirRecurse(mediaDir);
						auto ext = extensionForMediaType(block.media_type);
						auto imgPath = buildPath(mediaDir, randomUUID().toString() ~ ext);
						auto decoded = Base64.decode(block.data);
						write(imgPath, decoded);
						fileMentions ~= "@" ~ imgPath;
					}
				}
				else if (block.type == "file" && block.data.length > 0)
				{
					auto displayName = block.name.length > 0 ? block.name : "attachment";
					ContentBlock uiBlock;
					uiBlock.type = "file";
					uiBlock.name = displayName;
					uiBlock.media_type = block.media_type;
					displayBlocks ~= uiBlock;
					if (profileRoot_.length > 0)
					{
						auto mediaDir = buildPath(profileRoot_, "cydo-media");
						mkdirRecurse(mediaDir);
						auto safeName = sanitizeAttachmentFileName(displayName);
						auto filePath = buildPath(mediaDir,
							randomUUID().toString()[0 .. 8] ~ "-" ~ safeName);
						auto decoded = Base64.decode(block.data);
						write(filePath, decoded);
						fileMentions ~= "@" ~ filePath;
					}
				}
				else if (block.type == "text")
				{
					displayBlocks ~= block;
				}
			}

			auto plainText = extractContentText(content);
			string wireContent = plainText;
			if (fileMentions.length > 0)
			{
				auto prefix = fileMentions.join(" ");
				wireContent = plainText.length > 0 ? (prefix ~ "\n" ~ plainText) : prefix;
			}

			ExpectedUserMessage exp;
			exp.correlationId = correlationId;
			exp.isContextBootstrap = isContextBootstrap;
			exp.isSteering = turnInProgress_;
			exp.wireContent = wireContent;
			exp.displayText = plainText;
			if (displayBlocks.length > 0)
				exp.displayBlocks = displayBlocks;
			else if (plainText.length > 0)
			{
				ContentBlock tb;
				tb.type = "text";
				tb.text = plainText;
				exp.displayBlocks = [tb];
			}
			auto wireLine = toJson(AgyWireUserInput("user", AgyWireUserMessage(wireContent)));
			if (!turnInProgress_)
			{
				if (interruptedResultNote_ !is null)
				{
					wireLine = toJson(AgyWireUserInput("user",
						AgyWireUserMessage(interruptedResultNote_ ~ "\n\n" ~ wireContent)));
					interruptedResultNote_ = null;
				}
				expectedUserMessages_ ~= exp;
				startTurn(wireLine);
			}
			else if (steeringHookInstalled)
			{
				// queue for the PreInvocation hook so agy injects the message mid-turn
				// before the very next model call; any remainder at turn end drains on stdin
				enqueueAgySteerMessage(agySteerQueuePath(wrapperDir_), wireContent);
				exp.viaHook = true;
				expectedUserMessages_ ~= exp;
			}
			else
			{
				// no hook to inject it: it starts the next turn instead
				pendingWireInputs_ ~= wireLine;
				expectedUserMessages_ ~= exp;
			}
		}
		catch (Exception e)
			return reject!AgentSubmissionReceipt(e);

		return resolve(AgentSubmissionReceipt.appServerAccepted);
	}

	void invalidatePendingSubmittedMessages()
	{
		rejectHeldMessages(new SubmissionHistoryCancelled(
			"Antigravity message submission was invalidated"));
		expectedUserMessages_ = null;
		pendingWireInputs_ = null;
		if (wrapperDir_.length > 0)
		{
			try
				clearAgySteerQueue(agySteerQueuePath(wrapperDir_));
			catch (Exception e)
				reportLineHandlerError("steering queue", e);
		}
	}

	private @property bool steeringHookInstalled() const
	{
		// prepareAgyWrapperDir installs the hook for every task session it can
		return wrapperDir_.length > 0 && cydoBinaryPath.length > 0;
	}

	private void startTurn(string wireLine)
	{
		staleTurnWire_ = staleErrorExitExpected_ ? wireLine : null;
		turnInProgress_ = true;
		process.sendMessage(wireLine);
	}

	private void startNextPendingTurn()
	{
		if (turnInProgress_ || pendingWireInputs_.length == 0
			|| process is null || process.exited || process.inputClosed)
			return;
		auto nextWire = pendingWireInputs_[0];
		pendingWireInputs_ = pendingWireInputs_[1 .. $];
		try
			startTurn(nextWire);
		catch (Exception e)
		{
			turnInProgress_ = false;
			pendingWireInputs_ = nextWire ~ pendingWireInputs_;
			reportLineHandlerError("queued input", e);
		}
	}

	@property bool supportsImages() const { return true; }

	void interrupt()
	{
		// agy stream-json has no in-band turn interrupt; user End/Kill stops the session
	}

	bool kill()
	{
		closingIntentionally_ = true;
		if (process is null || !process.kill())
			return false;
		beginEnding(EndingCause.requested, "killing Antigravity session");
		return true;
	}

	@property bool canKill() const { return process !is null && process.canKill; }

	@property void onReaped(void delegate() callback)
	{
		reapedHandler_ = callback;
		if (process !is null)
			process.onReaped = callback;
	}

	@property string killScope() const { return "SIGKILL the Antigravity process"; }

	void end(EndMode mode)
	{
		closingIntentionally_ = true;
		if (mode == EndMode.terminate)
		{
			if (process !is null)
				process.terminate();
		}
		if (process !is null)
			process.closeInput();
		beginEnding(EndingCause.requested, "ending Antigravity session");
	}

	@property void onEnding(void delegate(EndingCause, string) callback)
	{
		ending_.handler = callback;
	}

	@property bool inputClosed()
	{
		return !switchingModel_ && (process is null || process.inputClosed);
	}

	@property void onNativeSessionStarted(void delegate(string sessionId) callback)
	{
		nativeSessionStartedHandler_ = callback;
		if (nativeSessionId_ !is null && nativeSessionStartedHandler_)
			nativeSessionStartedHandler_(nativeSessionId_);
	}

	private void notifyNativeSessionStarted(string sessionId)
	{
		if (sessionId.length == 0)
			return;
		if (historyPathRegistrar_)
			historyPathRegistrar_(sessionId);
		if (nativeSessionId_ !is null)
			return;
		nativeSessionId_ = sessionId;
		if (nativeSessionStartedHandler_)
			nativeSessionStartedHandler_(sessionId);
	}

	@property void onOutput(void delegate(TranslatedEvent) dg)
	{
		outputHandler_ = dg;
	}

	@property void onStderr(void delegate(string line) dg)
	{
		stderrHandler_ = dg;
	}

	@property void onExit(void delegate(int status) dg)
	{
		exitHandler_ = dg;
	}

	@property bool alive()
	{
		return switchingModel_ || (process !is null && !process.exited);
	}

	private void emitEvent(TranslatedEvent ev)
	{
		if (ev.ts == AbsTime.init)
			ev.ts = lineReceiptTs_;
		if (outputHandler_ && ev.translated.length > 0)
			outputHandler_(ev);
	}

	private void closeActiveTextItem()
	{
		if (activeTextItemId_.length == 0)
			return;
		ItemCompletedEvent comp;
		comp.item_id = activeTextItemId_;
		emitEvent(TranslatedEvent(toJson(comp), null));
		activeTextItemId_ = null;
		activeTextStepIdx_ = -1;
	}

	// invoked by the server's inotify tail as soon as agy flushes a transcript line,
	// surfacing mid-turn PreInvocation steering echoes and thinking blocks without poll delay
	void observeTailedTranscriptLine()
	{
		import std.datetime : Clock;
		lineReceiptTs_ = AbsTime(Clock.currStdTime);
		syncLiveTranscript();
	}

	private void emitLiveUserStep(int stepIdx, string anchor, string rawLine,
		string transcriptCleanText = null, bool isSteeringEcho = false)
	{
		if (stepIdx >= 0 && stepIdx in emittedUserSteps_)
			return;
		if (stepIdx >= 0)
			emittedUserSteps_[stepIdx] = true;

		if (!isSteeringEcho)
		{
			sawTurnAssistantResponse_ = false;
			sawTurnErrorStep_ = false;
		}
		closeActiveTextItem();

		// close any preceding assistant segment with a non-empty synthetic identity so
		// JsonlTracker never steals a persisted turn boundary while keeping chronological order
		if (hasOpenAssistantSegment_)
		{
			TurnStopEvent midStop;
			midStop.model = currentModel_;
			midStop.uuid = anchor ~ ":pre_user_stop";
			emitEvent(TranslatedEvent(toJson(midStop), null));
			hasOpenAssistantSegment_ = false;
			lastAssistantStepAnchor_ = null;
		}

		// stdin input arrives in the order it was written, so a user_input step is the
		// oldest message sent on stdin; a hook injection is matched by its text, since
		// a lost or late injection must not shift every later message onto the wrong
		// bubble, and one echo can carry several injected messages
		ExpectedUserMessage exp;
		bool hasExp = false;
		ExpectedUserMessage[] extraConsumed;
		ptrdiff_t pick = -1;
		foreach (i, ref candidate; expectedUserMessages_)
		{
			if (candidate.viaHook != isSteeringEcho)
				continue;
			if (!isSteeringEcho || echoCarriesAgyMessage(transcriptCleanText, candidate.displayText))
			{
				pick = cast(ptrdiff_t) i;
				break;
			}
		}
		if (pick < 0 && isSteeringEcho)
			foreach (i, ref candidate; expectedUserMessages_)
				if (candidate.viaHook)
				{
					pick = cast(ptrdiff_t) i;
					break;
				}
		if (pick >= 0)
		{
			exp = expectedUserMessages_[pick];
			expectedUserMessages_ = expectedUserMessages_[0 .. pick] ~ expectedUserMessages_[pick + 1 .. $];
			hasExp = true;

			if (isSteeringEcho && transcriptCleanText.length > exp.displayText.length)
			{
				ExpectedUserMessage[] rest;
				foreach (ref candidate; expectedUserMessages_)
				{
					if (candidate.viaHook && echoCarriesAgyMessage(transcriptCleanText, candidate.displayText))
						extraConsumed ~= candidate;
					else
						rest ~= candidate;
				}
				expectedUserMessages_ = rest;
			}
		}

		ItemStartedEvent uev;
		uev.item_id = anchor;
		uev.uuid = anchor;
		uev.item_type = "user_message";
		if (isSteeringEcho)
			uev.is_steering = true;

		if (hasExp)
		{
			string effectiveText = (extraConsumed.length > 0 && transcriptCleanText.length > 0)
				? transcriptCleanText : exp.displayText;
			uev.text = effectiveText;
			if (exp.isSteering)
				uev.is_steering = true;
			if (extraConsumed.length == 0 && exp.displayBlocks.length > 0)
				uev.content = exp.displayBlocks;
			else if (effectiveText.length > 0)
			{
				ContentBlock tb;
				tb.type = "text";
				tb.text = effectiveText;
				uev.content = [tb];
			}
			if (exp.correlationId.length > 0)
				uev.correlation_id = exp.correlationId;
		}
		else if (transcriptCleanText.length > 0)
		{
			uev.text = transcriptCleanText;
			ContentBlock tb;
			tb.type = "text";
			tb.text = transcriptCleanText;
			uev.content = [tb];
		}

		emitEvent(TranslatedEvent(toJson(uev), rawLine, lineReceiptTs_, 0,
			hasExp && exp.isContextBootstrap));

		foreach (ref extra; extraConsumed)
		{
			if (extra.correlationId.length == 0)
				continue;
			UserMessageConsumedEvent cons;
			cons.uuid = "";
			cons.consumed_as = "steering";
			cons.correlation_id = extra.correlationId;
			cons.native_uuid = anchor;
			emitEvent(TranslatedEvent(toJson(cons), null));
		}
	}

	// agy omits thinking payloads and PreInvocation SYSTEM_SDK steering steps from stdout
	// step_update events, so tail complete lines from transcript_full.jsonl during live turns
	private void syncLiveTranscript()
	{
		auto sid = nativeSessionId_.length > 0 ? nativeSessionId_ : resumeSessionId_;
		if (sid.length == 0 || profileRoot_.length == 0)
			return;

		auto tPath = AgyAgent.transcriptFullPath(profileRoot_, sid);
		if (!exists(tPath) || !isFile(tPath))
			return;

		try
		{
			auto totalSize = getSize(tPath);
			if (totalSize <= tailedTranscriptBytes_)
				return;

			auto f = File(tPath, "rb");
			f.seek(cast(long) tailedTranscriptBytes_);
			size_t toRead = cast(size_t) (totalSize - tailedTranscriptBytes_);
			auto buf = new ubyte[toRead];
			auto slice = f.rawRead(buf);
			if (slice.length == 0)
				return;

			auto chunk = cast(string) slice;
			auto lastNl = chunk.lastIndexOf('\n');
			if (lastNl < 0)
				return;

			auto completeChunk = chunk[0 .. cast(size_t) lastNl + 1];
			tailedTranscriptBytes_ += completeChunk.length;

			foreach (rawLine; completeChunk.lineSplitter)
			{
				auto trimmed = rawLine.strip();
				if (trimmed.length == 0)
					continue;
				if (!trimmed.canFind(`"PLANNER_RESPONSE"`) && !trimmed.canFind(`"USER_INPUT"`)
					&& !trimmed.canFind(`"SYSTEM_MESSAGE"`))
					continue;
				JSONValue j;
				try j = parseJSON(trimmed);
				catch (Exception) continue;
				if (j.type != JSONType.object || "type" !in j.object
					|| j.object["type"].type != JSONType.string || "step_index" !in j.object)
					continue;
				auto idxVal = j.object["step_index"];
				if (idxVal.type != JSONType.integer && idxVal.type != JSONType.uinteger)
					continue;
				int sIdx = cast(int) idxVal.integer;
				string typ = j.object["type"].str;

				if (typ == "SYSTEM_MESSAGE")
				{
					string sysBody = ("content" in j.object && j.object["content"].type == JSONType.string)
						? j.object["content"].str.strip() : "";
					if (sysBody.length == 0 || sIdx in emittedSystemSteps_)
						continue;
					emittedSystemSteps_[sIdx] = true;

					string bgTaskId, bgResultBody;
					if (parseAgyBackgroundTaskCompletion(sysBody, bgTaskId, bgResultBody))
					{
						if (auto origItemId = bgTaskId in liveBgTaskItemIds_)
						{
							bool bgHasExitCode = false;
							int bgExitCode = 0;
							auto bgCleanOut = stripAgyToolOutputHeader(bgResultBody, "run_command",
								bgHasExitCode, bgExitCode);
							ItemResultEvent bgResEv;
							bgResEv.item_id = *origItemId;
							bgResEv.content = JSONFragment(toJson(bgCleanOut));
							if (bgHasExitCode && bgExitCode != 0)
								bgResEv.is_error = true;
							bgResEv.tool_result = buildAgyCommandToolResult(bgHasExitCode, bgExitCode, bgTaskId);
							emitEvent(TranslatedEvent(toJson(bgResEv), rawLine));
							liveBgTaskItemIds_.remove(bgTaskId);
							continue;
						}
					}

					closeActiveTextItem();
					if (hasOpenAssistantSegment_)
					{
						TurnStopEvent sysStop;
						sysStop.model = currentModel_;
						sysStop.uuid = format!"step:%d:pre_sys_stop"(sIdx);
						emitEvent(TranslatedEvent(toJson(sysStop), null));
						hasOpenAssistantSegment_ = false;
						lastAssistantStepAnchor_ = null;
					}

					auto sysId = format!"step:%d:sys"(sIdx);
					ContentBlock sysCb;
					sysCb.type = "text";
					sysCb.text = sysBody;
					ItemStartedEvent sysEv;
					sysEv.item_id = sysId;
					sysEv.uuid = sysId;
					sysEv.item_type = "user_message";
					sysEv.text = sysBody;
					sysEv.content = [sysCb];
					sysEv.is_meta = true;
					sysEv.is_synthetic = true;
					emitEvent(TranslatedEvent(toJson(sysEv), rawLine));
					continue;
				}

				if (typ == "USER_INPUT")
				{
					string src = ("source" in j.object && j.object["source"].type == JSONType.string)
						? j.object["source"].str : "";
					string body = ("content" in j.object && j.object["content"].type == JSONType.string)
						? j.object["content"].str : "";
					// handle SYSTEM_SDK PreInvocation steering here because stdout omits it;
					// leave normal USER_EXPLICIT steps to stdout step_update unless mid-turn
					if (src == "SYSTEM_SDK" && isCanonicalAgyUserInput(src, body))
					{
						auto cleanText = stripAgyUserInputTags(body);
						emitLiveUserStep(sIdx, format!"step:%d"(sIdx), rawLine, cleanText, true);
					}
					continue;
				}

				if (typ == "PLANNER_RESPONSE")
				{
					seenPlannerSteps_[sIdx] = true;
					// capture full untruncated tool call args (CommandLine, toolSummary,
					// WaitMsBeforeAsync, etc.) because agy stdout step_update truncates
					// tool_info inputs at 512 runes and omits metadata fields
					if ("tool_calls" in j.object && j.object["tool_calls"].type == JSONType.array)
					{
						foreach (k, tc; j.object["tool_calls"].array)
						{
							if (tc.type != JSONType.object)
								continue;
							int toolStepIdx = sIdx + 1 + cast(int) k;
							string rawTcName = ("name" in tc.object && tc.object["name"].type == JSONType.string)
								? tc.object["name"].str : "";
							auto fullFrag = extractAgyToolArgsFragment(tc);
							string tcMcpServer, tcMcpTool;
							JSONFragment tcMcpArgs;
							if (agyMcpCallTarget(rawTcName, fullFrag, tcMcpServer, tcMcpTool, tcMcpArgs))
								fullFrag = tcMcpArgs;
							fullToolInputsByStep_[toolStepIdx] = fullFrag;
							if (auto existingToolId = toolStepIdx in emittedToolItemIdsByStep_)
							{
								if (toolStepIdx !in enrichedToolSteps_)
								{
									enrichedToolSteps_[toolStepIdx] = true;
									ItemCompletedEvent enrichEv;
									enrichEv.item_id = *existingToolId;
									enrichEv.input = fullFrag;
									emitEvent(TranslatedEvent(toJson(enrichEv), null));
								}
							}
						}
					}
					if ("thinking" !in j.object || j.object["thinking"].type != JSONType.string)
						continue;
					auto thinking = j.object["thinking"].str;
					if (thinking.length == 0 || sIdx in emittedThinkingSteps_)
						continue;
					emittedThinkingSteps_[sIdx] = true;
					if (!turnInProgress_)
					{
						// landed after its turn closed (past the result's wait): shown on
						// its own rather than dropped; a reload puts it in place
						auto lateId = format!"step:%d:thinking"(sIdx);
						ItemStartedEvent lateStart;
						lateStart.item_id = lateId;
						lateStart.item_type = "thinking";
						lateStart.text = thinking;
						emitEvent(TranslatedEvent(toJson(lateStart), null));
						ItemCompletedEvent lateComp;
						lateComp.item_id = lateId;
						emitEvent(TranslatedEvent(toJson(lateComp), null));
						TurnStopEvent lateStop;
						lateStop.model = currentModel_;
						lateStop.uuid = format!"step:%d:late_thinking"(sIdx);
						emitEvent(TranslatedEvent(toJson(lateStop), null));
						continue;
					}

					if (hasOpenAssistantSegment_ && lastAssistantStepAnchor_.length > 0
						&& lastAssistantStepAnchor_ != format!"step:%d"(sIdx))
					{
						closeActiveTextItem();
						TurnStopEvent segStop;
						segStop.model = currentModel_;
						segStop.uuid = lastAssistantStepAnchor_ ~ ":seg";
						emitEvent(TranslatedEvent(toJson(segStop), null));
						hasOpenAssistantSegment_ = false;
					}
					lastAssistantStepAnchor_ = format!"step:%d"(sIdx);

					auto thinkId = format!"step:%d:thinking"(sIdx);
					hasOpenAssistantSegment_ = true;
					ItemStartedEvent startEv;
					startEv.item_id = thinkId;
					startEv.item_type = "thinking";
					startEv.text = thinking;
					emitEvent(TranslatedEvent(toJson(startEv), null));

					ItemCompletedEvent compEv;
					compEv.item_id = thinkId;
					emitEvent(TranslatedEvent(toJson(compEv), null));
				}
			}
		}
		catch (Exception e)
			reportLineHandlerError("transcript tail", e);

		if (deferredResultLine_ !is null && awaitedPlannerStep_ in seenPlannerSteps_)
			flushDeferredResult();
	}

	private static UsageInfo parseUsageObject(JSONValue uObj)
	{
		UsageInfo usage;
		if (uObj.type != JSONType.object)
			return usage;
		if ("input_tokens" in uObj.object
			&& (uObj.object["input_tokens"].type == JSONType.integer
				|| uObj.object["input_tokens"].type == JSONType.uinteger))
			usage.input_tokens = cast(int) uObj.object["input_tokens"].integer;
		if ("output_tokens" in uObj.object
			&& (uObj.object["output_tokens"].type == JSONType.integer
				|| uObj.object["output_tokens"].type == JSONType.uinteger))
			usage.output_tokens = cast(int) uObj.object["output_tokens"].integer;
		return usage;
	}

	private static int durationToMs(JSONValue obj, string key)
	{
		if (obj.type != JSONType.object || key !in obj.object)
			return 0;
		auto v = obj.object[key];
		if (v.type == JSONType.float_)
			return cast(int) (v.floating * 1000.0);
		if (v.type == JSONType.integer || v.type == JSONType.uinteger)
			return cast(int) (v.integer * 1000);
		return 0;
	}

	private void flushDeferredResult()
	{
		// a fired timer is already off ae's queue, and cancelling it again asserts
		if (resultFlushTimer_ !is null && resultFlushTimer_.isWaiting())
			resultFlushTimer_.cancel();
		resultFlushTimer_ = null;
		if (deferredResultLine_ is null)
			return;
		auto line = deferredResultLine_;
		deferredResultLine_ = null;
		awaitedPlannerStep_ = -1;
		handleStdoutLine(line, true);
	}

	private void handleStdoutLine(string rawLine, bool resultWaitDone = false)
	{
		// anything agy says after a held result comes after it
		if (!resultWaitDone)
			flushDeferredResult();

		import std.datetime : Clock;
		lineReceiptTs_ = AbsTime(Clock.currStdTime);

		auto trimmed = rawLine.strip();
		if (trimmed.length == 0)
			return;
		// agy is still talking, so the process outlived the stale-error result
		staleErrorExitExpected_ = false;
		staleTurnWire_ = null;

		JSONValue root;
		try
			root = parseJSON(trimmed);
		catch (Exception)
		{
			emitEvent(TranslatedEvent(makeUnrecognizedEvent("non-JSON output"), toJson(rawLine)));
			return;
		}

		if (root.type != JSONType.object || "event" !in root.object
			|| root.object["event"].type != JSONType.string)
		{
			emitEvent(TranslatedEvent(makeUnrecognizedEvent("missing event field"), rawLine));
			return;
		}

		string evKind = root.object["event"].str;
		string convId = ("conversation_id" in root.object
			&& root.object["conversation_id"].type == JSONType.string)
			? root.object["conversation_id"].str : "";

		if (evKind == "init")
		{
			string cwd;
			string permMode = "bypassPermissions";
			string model = configuredModel_;
			string[] tools;

			if ("init" in root.object && root.object["init"].type == JSONType.object)
			{
				auto initObj = root.object["init"];
				if (convId.length == 0 && "conversation_id" in initObj.object
					&& initObj.object["conversation_id"].type == JSONType.string)
					convId = initObj.object["conversation_id"].str;
				if ("cwd" in initObj.object && initObj.object["cwd"].type == JSONType.string)
					cwd = initObj.object["cwd"].str;
				if ("permission_mode" in initObj.object
					&& initObj.object["permission_mode"].type == JSONType.string)
					permMode = initObj.object["permission_mode"].str;
				if ("model" in initObj.object && initObj.object["model"].type == JSONType.string
					&& initObj.object["model"].str.length > 0)
					model = initObj.object["model"].str;
				if ("tools" in initObj.object && initObj.object["tools"].type == JSONType.array)
				{
					foreach (t; initObj.object["tools"].array)
						if (t.type == JSONType.string)
							tools ~= t.str;
				}
			}

			if (model.length > 0)
				currentModel_ = model;
			if (convId.length > 0)
				notifyNativeSessionStarted(convId);

			if (!emittedSessionInit_)
			{
				emittedSessionInit_ = true;
				SessionInitEvent initEv;
				initEv.session_id = convId;
				initEv.model = currentModel_;
				initEv.cwd = cwd;
				initEv.tools = tools;
				initEv.permission_mode = permMode;
				initEv.agent = "agy";
				initEv.agent_name = agentName_;
				initEv.supports_file_revert = false;
				emitEvent(TranslatedEvent(toJson(initEv), rawLine));
			}
			return;
		}

		if (evKind == "step_update")
		{
			if ("step_update" !in root.object || root.object["step_update"].type != JSONType.object)
				return;
			auto su = root.object["step_update"];
			if (convId.length == 0 && "conversation_id" in su.object
				&& su.object["conversation_id"].type == JSONType.string)
				convId = su.object["conversation_id"].str;
			if (convId.length > 0 && nativeSessionId_ is null)
				notifyNativeSessionStarted(convId);

			int stepIdx = ("step_index" in su.object
				&& (su.object["step_index"].type == JSONType.integer
					|| su.object["step_index"].type == JSONType.uinteger))
				? cast(int) su.object["step_index"].integer : -1;
			string state = ("state" in su.object && su.object["state"].type == JSONType.string)
				? su.object["state"].str : "";
			string stepType = ("step_type" in su.object && su.object["step_type"].type == JSONType.string)
				? su.object["step_type"].str : "";
			string anchor = stepIdx >= 0 ? format!"step:%d"(stepIdx) : randomUUID().toString();

			if (stepType == "user_input")
			{
				syncLiveTranscript();
				emitLiveUserStep(stepIdx, anchor, rawLine, null, false);
				return;
			}

			if (stepType == "agent_response")
			{
				syncLiveTranscript();
				if (hasOpenAssistantSegment_ && lastAssistantStepAnchor_.length > 0
					&& lastAssistantStepAnchor_ != anchor)
				{
					closeActiveTextItem();
					TurnStopEvent segStop;
					segStop.model = currentModel_;
					segStop.uuid = lastAssistantStepAnchor_ ~ ":seg";
					emitEvent(TranslatedEvent(toJson(segStop), null));
					hasOpenAssistantSegment_ = false;
				}
				lastAssistantStepAnchor_ = anchor;

				string delta = ("text_delta" in su.object && su.object["text_delta"].type == JSONType.string)
					? su.object["text_delta"].str : "";
				auto textId = anchor ~ ":text";

				if (delta.length > 0)
				{
					sawTurnAssistantResponse_ = true;
					hasOpenAssistantSegment_ = true;
					if (activeTextItemId_ != textId)
					{
						closeActiveTextItem();
						activeTextItemId_ = textId;
						activeTextStepIdx_ = stepIdx;
						ItemStartedEvent startEv;
						startEv.item_id = textId;
						startEv.item_type = "text";
						emitEvent(TranslatedEvent(toJson(startEv), null));
					}
					ItemDeltaEvent deltaEv;
					deltaEv.item_id = textId;
					deltaEv.delta_type = "text_delta";
					deltaEv.content = delta;
					emitEvent(TranslatedEvent(toJson(deltaEv), rawLine));
				}

				if (state == "DONE")
				{
					if (activeTextStepIdx_ == stepIdx)
						closeActiveTextItem();
					syncLiveTranscript();
				}
				return;
			}

			if (stepType == "tool" || stepType == "subagent")
			{
				closeActiveTextItem();
				syncLiveTranscript();

				string rawToolName = ("tool_name" in su.object && su.object["tool_name"].type == JSONType.string)
					? su.object["tool_name"].str : "";
				JSONValue toolInfo;
				bool hasToolInfo = ("tool_info" in su.object && su.object["tool_info"].type == JSONType.object);
				if (hasToolInfo)
				{
					toolInfo = su.object["tool_info"];
					if (rawToolName.length == 0 && "name" in toolInfo.object
						&& toolInfo.object["name"].type == JSONType.string)
						rawToolName = toolInfo.object["name"].str;
				}
				if (rawToolName.length == 0)
					rawToolName = stepType == "subagent" ? "invoke_subagent" : "tool";

				JSONFragment inputFrag = hasToolInfo
					? extractAgyToolArgsFragment(toolInfo)
					: JSONFragment("{}");
				string mcpServer, mcpTool;
				JSONFragment mcpArgs;
				immutable isMcpCall = agyMcpCallTarget(rawToolName, inputFrag,
					mcpServer, mcpTool, mcpArgs);
				if (isMcpCall)
					inputFrag = mcpArgs;
				bool usedFullTranscriptInput = false;
				if (auto fullInput = stepIdx in fullToolInputsByStep_)
				{
					inputFrag = *fullInput;
					usedFullTranscriptInput = true;
				}

				string toolId;
				if (auto existing = stepIdx in activeToolItemIds_)
				{
					toolId = *existing;
				}
				else
				{
					toolId = anchor ~ ":tool:0";
					activeToolItemIds_[stepIdx] = toolId;
					activeToolRawNames_[stepIdx] = rawToolName;
					emittedToolItemIdsByStep_[stepIdx] = toolId;
					if (usedFullTranscriptInput)
						enrichedToolSteps_[stepIdx] = true;

					string canonName, toolServer, toolSource;
					decomposeAgyToolName(rawToolName, canonName, toolServer, toolSource);
					if (isMcpCall)
					{
						canonName = mcpTool;
						toolServer = mcpServer;
						toolSource = "mcp";
					}

					ItemStartedEvent startEv;
					startEv.item_id = toolId;
					startEv.item_type = "tool_use";
					startEv.name = canonName;
					startEv.tool_server = toolServer;
					startEv.tool_source = toolSource;
					startEv.input = inputFrag;
					emitEvent(TranslatedEvent(toJson(startEv), rawLine));

					// complete the tool_use block and close this assistant step immediately while
					// the tool runs: ToolCall keeps its live spinner until item/result arrives, and
					// closing streaming lets mid-turn steering bubbles append below the tool card
					ItemCompletedEvent compEv;
					compEv.item_id = toolId;
					compEv.input = inputFrag;
					emitEvent(TranslatedEvent(toJson(compEv), null));

					TurnStopEvent stepStop;
					stepStop.model = currentModel_;
					stepStop.uuid = anchor ~ ":tool_step";
					emitEvent(TranslatedEvent(toJson(stepStop), null));
					hasOpenAssistantSegment_ = false;
					lastAssistantStepAnchor_ = null;
				}

				if (state == "DONE" || state == "ERROR")
				{
					string outputStr;
					bool isErr = (state == "ERROR");
					if (hasToolInfo)
					{
						if ("output" in toolInfo.object && toolInfo.object["output"].type == JSONType.string)
							outputStr = toolInfo.object["output"].str;
						if ("error" in toolInfo.object && toolInfo.object["error"].type == JSONType.object)
						{
							auto errObj = toolInfo.object["error"];
							string errMsg = ("message" in errObj.object && errObj.object["message"].type == JSONType.string)
								? errObj.object["message"].str : "";
							if (errMsg.length > 0)
							{
								isErr = true;
								if (outputStr.length == 0)
									outputStr = errMsg;
							}
						}
					}

					bool hasExitCode = false;
					int exitCode = 0;
					auto cleanOut = stripAgyToolOutputHeader(outputStr, rawToolName, hasExitCode, exitCode);
					if (hasExitCode && exitCode != 0)
						isErr = true;

					string bgId = rawToolName == "run_command"
						? extractAgyBackgroundTaskId(cleanOut)
						: null;
					if (bgId.length > 0)
						liveBgTaskItemIds_[bgId] = toolId;

					ItemResultEvent resEv;
					resEv.item_id = toolId;
					resEv.content = JSONFragment(toJson(cleanOut));
					if (isErr)
						resEv.is_error = true;
					resEv.tool_result = buildAgyCommandToolResult(hasExitCode, exitCode, bgId);
					emitEvent(TranslatedEvent(toJson(resEv), rawLine));

					if ("subagent_info" in su.object && su.object["subagent_info"].type == JSONType.object)
					{
						auto subInfo = su.object["subagent_info"];
						if ("subagents" in subInfo.object && subInfo.object["subagents"].type == JSONType.array)
						{
							foreach (sa; subInfo.object["subagents"].array)
							{
								if (sa.type != JSONType.object)
									continue;
								string subId = ("conversation_id" in sa.object
									&& sa.object["conversation_id"].type == JSONType.string)
									? sa.object["conversation_id"].str : "";
								string role = ("role" in sa.object && sa.object["role"].type == JSONType.string)
									? sa.object["role"].str : "Subagent";
								string typeName = ("type_name" in sa.object
									&& sa.object["type_name"].type == JSONType.string)
									? sa.object["type_name"].str : "";
								if (subId.length > 0)
								{
									TaskStartedEvent tse;
									tse.task_id = subId;
									tse.tool_use_id = toolId;
									tse.description = role;
									tse.task_type = typeName;
									emitEvent(TranslatedEvent(toJson(tse), null));
								}
							}
						}
					}

					activeToolItemIds_.remove(stepIdx);
					activeToolRawNames_.remove(stepIdx);
				}
				return;
			}

			if (stepType == "checkpoint" && state == "DONE")
			{
				SessionCompactedEvent compEv;
				compEv.compact_metadata.trigger = "checkpoint";
				emitEvent(TranslatedEvent(toJson(compEv), rawLine));
				return;
			}

			if (stepType == "error_message")
			{
				sawTurnErrorStep_ = true;
				if (state == "DONE")
				{
					TaskDiagnosticEvent diag;
					diag.severity = TaskDiagnosticSeverity.error;
					diag.subject = "Antigravity error";
					diag.body = ("text_delta" in su.object && su.object["text_delta"].type == JSONType.string
						&& su.object["text_delta"].str.length > 0)
						? su.object["text_delta"].str
						: "Antigravity reported an error step";
					emitEvent(TranslatedEvent(toJson(diag), rawLine));
				}
				return;
			}
			return;
		}

		if (evKind == "result")
		{
			closeActiveTextItem();
			syncLiveTranscript();

			string status = "SUCCESS";
			string responseText;
			string errText;
			int durationMs = 0;
			int numTurns = 1;
			UsageInfo usage;

			if ("result" in root.object && root.object["result"].type == JSONType.object)
			{
				auto resObj = root.object["result"];
				if (convId.length == 0 && "conversation_id" in resObj.object
					&& resObj.object["conversation_id"].type == JSONType.string)
					convId = resObj.object["conversation_id"].str;
				if ("status" in resObj.object && resObj.object["status"].type == JSONType.string)
					status = resObj.object["status"].str;
				if ("response" in resObj.object && resObj.object["response"].type == JSONType.string)
					responseText = resObj.object["response"].str;
				if ("error" in resObj.object && resObj.object["error"].type == JSONType.string)
					errText = resObj.object["error"].str;
				durationMs = durationToMs(resObj, "duration_seconds");
				if ("num_turns" in resObj.object
					&& (resObj.object["num_turns"].type == JSONType.integer
						|| resObj.object["num_turns"].type == JSONType.uinteger))
					numTurns = max(1, cast(int) resObj.object["num_turns"].integer);
				if ("usage" in resObj.object)
					usage = parseUsageObject(resObj.object["usage"]);
			}

			// trajectorylog flushes transcript_full.jsonl asynchronously, so the final step's
			// thinking may not be on disk yet; hold the result until the transcript tail
			// delivers that step or a short wait passes, without blocking the event loop
			if (!resultWaitDone && lastAssistantStepAnchor_.length > 0)
			{
				int lastIdx;
				if (parseAgyStepAnchor(lastAssistantStepAnchor_, lastIdx)
					&& lastIdx >= 0 && lastIdx !in seenPlannerSteps_)
				{
					deferredResultLine_ = rawLine;
					awaitedPlannerStep_ = lastIdx;
					resultFlushTimer_ = setTimeout(&flushDeferredResult, 300.msecs);
					return;
				}
			}

			if (convId.length > 0 && nativeSessionId_ is null)
				notifyNativeSessionStarted(convId);

			if (hasOpenAssistantSegment_ || lastAssistantStepAnchor_.length > 0)
			{
				TurnStopEvent stopEv;
				stopEv.model = currentModel_;
				stopEv.usage = usage;
				stopEv.uuid = lastAssistantStepAnchor_.length > 0
					? lastAssistantStepAnchor_
					: ("result:" ~ randomUUID().toString());
				emitEvent(TranslatedEvent(toJson(stopEv), null));
				lastAssistantStepAnchor_ = null;
				hasOpenAssistantSegment_ = false;
			}

			bool isErr = (status != "SUCCESS" && status != "DONE" && status.length > 0)
				|| errText.length > 0;
			// discard stale historical error_message steps surfaced by agy's initialStepIndex=0
			// failureFromTrajectory race when the current turn produced a response with no error step
			staleErrorExitExpected_ = false;
			if (isErr && sawTurnAssistantResponse_ && !sawTurnErrorStep_ && responseText.length > 0)
			{
				isErr = false;
				status = "SUCCESS";
				errText = null;
				staleErrorExitExpected_ = true;
			}
			sawTurnAssistantResponse_ = false;
			sawTurnErrorStep_ = false;

			TurnResultEvent resEv;
			resEv.subtype = isErr ? "error" : "success";
			resEv.is_error = isErr;
			resEv.result = responseText;
			resEv.num_turns = numTurns;
			resEv.duration_ms = durationMs;
			resEv.total_cost_usd = 0.0;
			resEv.usage = usage;
			if (errText.length > 0)
				resEv.errors = [errText];
			if (currentModel_.length > 0)
			{
				ModelUsageInfo mui;
				mui.input_tokens = usage.input_tokens;
				mui.output_tokens = usage.output_tokens;
				resEv.model_usage[currentModel_] = mui;
			}

			// claim any steering messages the hook did not deliver (sent during the final
			// step after the last PreInvocation hook, or left claimed by a hook agy killed)
			// so they start the next turn on stdin, in order
			if (steeringHookInstalled)
			{
				try
				{
					auto leftover = claimAgySteerMessages(agySteerQueuePath(wrapperDir_), true);
					string[] leftoverWires;
					foreach (msg; leftover.messages)
					{
						leftoverWires ~= toJson(AgyWireUserInput("user", AgyWireUserMessage(msg)));
						foreach (ref candidate; expectedUserMessages_)
							if (candidate.viaHook && candidate.wireContent == msg)
							{
								candidate.viaHook = false;
								break;
							}
					}
					pendingWireInputs_ = leftoverWires ~ pendingWireInputs_;
					releaseAgySteerClaim(leftover);
				}
				catch (Exception e)
					reportLineHandlerError("steering queue", e);
			}

			turnInProgress_ = false;
			emitEvent(TranslatedEvent(toJson(resEv), rawLine));
			startNextPendingTurn();
			return;
		}

		emitEvent(TranslatedEvent(makeUnrecognizedEvent("unknown agy event: " ~ evKind), rawLine));
	}
}

unittest
{
	import std.file : tempDir;

	// timestamp normalization handles Go RFC3339Nano fractional precisions
	assert(parseAgyTimestamp("2026-10-30T00:57:32.123456789-07:00") != AbsTime.init);
	assert(parseAgyTimestamp("2026-10-30T00:57:32.5Z") != AbsTime.init);
	assert(parseAgyTimestamp("2026-10-30T00:57:32Z") != AbsTime.init);

	// mcp tool name decomposition handles single-underscore agy names
	string name, srv, src;
	decomposeAgyToolName("mcp_cydo_AskUserQuestion", name, srv, src);
	assert(name == "AskUserQuestion" && srv == "cydo" && src == "mcp");

	string bName, bSrv, bSrc;
	decomposeAgyToolName("run_command", bName, bSrv, bSrc);
	assert(bName == "run_command" && bSrv.length == 0 && bSrc.length == 0);

	// lazily loaded mcp tools arrive wrapped in call_mcp_tool
	string mSrv, mTool;
	JSONFragment mArgs;
	assert(agyMcpCallTarget("call_mcp_tool",
		JSONFragment(`{"ServerName":"cydo","ToolName":"AskUserQuestion","Arguments":{"q":1}}`),
		mSrv, mTool, mArgs));
	assert(mSrv == "cydo" && mTool == "AskUserQuestion" && parseJSON(mArgs.json)["q"].integer == 1);
	assert(!agyMcpCallTarget("run_command",
		JSONFragment(`{"ServerName":"cydo","ToolName":"AskUserQuestion"}`), mSrv, mTool, mArgs));

	// user prompt extraction and replacement preserve surrounding xml metadata
	auto wrapped = "<USER_REQUEST>\nhello world\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\nfoo\n</ADDITIONAL_METADATA>";
	assert(stripAgyUserInputTags(wrapped) == "hello world");
	auto replaced = replaceAgyUserRequestText(wrapped, "updated prompt");
	assert(stripAgyUserInputTags(replaced) == "updated prompt");
	assert(replaced.canFind("<ADDITIONAL_METADATA>"));

	// tool output header stripping extracts run_command exit code and body
	bool hasCode;
	int code;
	auto cmdOut = stripAgyToolOutputHeader(
		"Created At: 2026-10-30T00:00:00Z\nCompleted At: 2026-10-30T00:00:01Z\nCommand exited with code 2.\n\nCommand output:\nboom\n",
		"run_command", hasCode, code);
	assert(hasCode && code == 2 && cmdOut == "boom\n");

	// multi-step agent_turn undo anchor resolves back to first step of the assistant turn
	auto sampleTranscript = [
		`{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","content":"<USER_REQUEST>\nhi\n</USER_REQUEST>"}`,
		`{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","content":"","tool_calls":[{"name":"read_file","arguments":{}}]}`,
		`{"step_index":2,"source":"SYSTEM","type":"GENERIC","status":"DONE","content":"ok"}`,
		`{"step_index":3,"source":"MODEL","type":"PLANNER_RESPONSE","content":"done"}`,
	].join("\n");
	assert(resolveAgyUndoAnchor(sampleTranscript, "step:3") == "step:1");
	assert(resolveAgyUndoAnchor(sampleTranscript, "step:0") == "step:0");

	// replay translation populates user_message content blocks, "args" tool inputs, and thinking order
	auto agent = new AgyAgent();
	agent.resetHistoryReplay();
	auto ev0 = agent.translateHistoryLine(
		`{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","content":"<USER_REQUEST>\nfirst\n</USER_REQUEST>"}`, 1);
	assert(ev0.length == 2);
	assert(ev0[0].translated.canFind(`"type":"session/init"`) && ev0[0].translated.canFind(`"agent":"agy"`));
	assert(ev0[1].translated.canFind(`"item_type":"user_message"`) && ev0[1].translated.canFind(`"uuid":"step:0"`));
	assert(ev0[1].translated.canFind(`"content":[{"type":"text","text":"first"}]`));

	// verify per-step turn/stop boundaries and SYSTEM_SDK mid-turn steering replay
	auto ev1 = agent.translateHistoryLine(
		`{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","thinking":"hmm","content":"checking","tool_calls":[{"name":"run_command","args":{"CommandLine":"echo hi"}}]}`, 2);
	assert(ev1.length == 7);
	assert(ev1[0].translated.canFind(`"item_type":"thinking"`));
	assert(ev1[2].translated.canFind(`"item_type":"text"`));
	assert(ev1[4].translated.canFind(`"CommandLine":"echo hi"`));
	assert(ev1[6].translated.canFind(`"type":"turn/stop"`) && !ev1[6].translated.canFind(`"uuid"`));
	auto ev2 = agent.translateHistoryLine(
		`{"step_index":2,"source":"SYSTEM","type":"GENERIC","status":"DONE","content":"Created At: t\nCompleted At: t\nok"}`, 3);
	assert(ev2.length == 1 && ev2[0].translated.canFind(`"type":"item/result"`));
	auto steerLine = `{"step_index":3,"source":"SYSTEM_SDK","type":"USER_INPUT","content":"<USER_REQUEST>\nmid-turn steer\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\nt\n</ADDITIONAL_METADATA>"}`;
	auto ev3 = agent.translateHistoryLine(steerLine, 4);
	assert(ev3.length == 1 && ev3[0].translated.canFind(`"item_type":"user_message"`));
	assert(ev3[0].translated.canFind(`"uuid":"step:3"`) && ev3[0].translated.canFind(`"is_steering":true`));
	assert(ev3[0].translated.canFind(`"content":[{"type":"text","text":"mid-turn steer"}]`));
	auto steerBoundaries = agent.extractPersistedHistoryBoundaries(steerLine, 3);
	assert(steerBoundaries.length == 1 && steerBoundaries[0].anchor == "step:3"
		&& steerBoundaries[0].kind == PersistedHistoryBoundaryKind.user);
	assert(agent.isForkableLine(steerLine) && agent.isUserMessageLine(steerLine));
	assert(agent.extractUserText(steerLine) == "mid-turn steer");

	// buildSessionArgs omits -p and --settings, and reconciles baked-in model effort suffixes
	SessionConfig sc;
	sc.model = "gemini-4-argon-high";
	sc.effort = "low";
	auto sArgs = AgySession.buildSessionArgs("agy", "conv-123", ["bwrap"], "/tmp-not-used", sc, "900K");
	assert(sArgs[0] == "bwrap" && sArgs[1] == "agy");
	assert(!sArgs.canFind("-p") && sArgs.canFind("--settings"));
	assert(sArgs.canFind(`{"contextWindow":"900K","queuedMessages":"send-immediately"}`)
		|| sArgs.canFind(`{"queuedMessages":"send-immediately","contextWindow":"900K"}`));
	assert(sArgs.canFind("--conversation") && sArgs.canFind("conv-123"));
	assert(sArgs.canFind("--model") && sArgs.canFind("gemini-4-argon"));
	assert(sArgs.canFind("--effort") && sArgs.canFind("low"));

	string nm, ne;
	normalizeAgyModelAndEffort("gemini-4-argon-high", "", nm, ne);
	assert(nm == "gemini-4-argon-high" && ne.length == 0);
	normalizeAgyModelAndEffort("claude-opus-5-5-high", "max", nm, ne);
	assert(nm == "claude-opus-5-5" && ne == "high");
	normalizeAgyModelAndEffort("gpt-oss-120b-medium", "high", nm, ne);
	assert(nm == "gpt-oss-120b" && ne == "medium");

	// wrapper directory creation tolerates 0-byte mcp_config.json and splits large system prompts
	import cydo.foundation.testing : TestDir;
	auto scratch = TestDir("agy-unittest");
	auto root = scratch.path;
	mkdirRecurse(buildPath(root, "config", "rules"));
	write(buildPath(root, "config", "mcp_config.json"), "");
	write(buildPath(root, "config", "rules", "user.md"), "existing rule");

	SessionConfig wrapCfg;
	wrapCfg.mcpSocketPath = "/run/user/1000/cydo.sock";
	char[] bigPrompt;
	bigPrompt.length = 25_000;
	bigPrompt[] = 'a';
	bigPrompt[15_000] = '\n';
	wrapCfg.appendSystemPrompt = cast(string) bigPrompt.idup;

	auto wDir = prepareAgyWrapperDir(root, "test", 42, wrapCfg, true);
	assert(exists(buildPath(wDir, "config", "mcp_config.json")));
	assert(exists(buildPath(wDir, "config", "hooks.json")));
	assert(readText(buildPath(wDir, "config", "hooks.json")).canFind("agy-steer-hook"));
	auto steerDir = agySteerQueuePath(wDir);
	enqueueAgySteerMessage(steerDir, "mid-turn steer 1");
	enqueueAgySteerMessage(steerDir, "mid-turn steer 2");
	auto claimedSteer = claimAgySteerMessages(steerDir, false);
	assert(claimedSteer.messages == ["mid-turn steer 1", "mid-turn steer 2"]);
	// a second reader finds nothing left to claim
	assert(claimAgySteerMessages(steerDir, false).messages.length == 0);
	// undelivered messages go back in order; a reader that never finished
	// leaves them claimed, and only the between-turns drain takes those
	returnAgySteerClaim(claimedSteer);
	auto orphaned = claimAgySteerMessages(steerDir, false);
	assert(orphaned.messages == ["mid-turn steer 1", "mid-turn steer 2"]);
	enqueueAgySteerMessage(steerDir, "mid-turn steer 3");
	assert(claimAgySteerMessages(steerDir, false).messages == ["mid-turn steer 3"]);
	enqueueAgySteerMessage(steerDir, "mid-turn steer 4");
	auto drained = claimAgySteerMessages(steerDir, true);
	assert(drained.messages == ["mid-turn steer 1", "mid-turn steer 2", "mid-turn steer 3", "mid-turn steer 4"]);
	releaseAgySteerClaim(drained);
	assert(claimAgySteerMessages(steerDir, true).messages.length == 0);
	assert(exists(buildPath(wDir, "config", "rules", "user.md")));
	assert(exists(buildPath(wDir, "config", "rules", "zz-cydo-system-01.md")));
	assert(exists(buildPath(wDir, "config", "rules", "zz-cydo-system-02.md")));
	assert(readText(buildPath(wDir, "config", "rules", "zz-cydo-system-01.md"))
		.startsWith("---\ntrigger: always_on\n---\n"));
	cleanupWrapperDir(wDir);
	assert(!exists(wDir));
	assert(exists(buildPath(root, "config", "rules", "user.md")));

	// compact transcript stringified args unwrap cleanly to json values
	auto compactTc = parseJSON(`{"args":{"CommandLine":"\"echo test\"","WaitMsBeforeAsync":"5000"}}`);
	auto compactFrag = extractAgyToolArgsFragment(compactTc);
	assert(compactFrag.json.canFind(`"CommandLine":"echo test"`));

	// default model resolves to gemini-4-argon (medium) and shorthand aliases map cleanly
	assert(agent.resolveModelSpec("large").model == "gemini-4-argon");
	assert(agent.resolveModelSpec("argon").model == "gemini-4-argon");
	assert(agent.resolveModelSpec("best").model == "gemini-4-argon-high");
	normalizeAgyModelAndEffort("argon", "", nm, ne);
	assert(nm == "gemini-4-argon" && ne.length == 0);

	// truncated step output recovers full output.txt even after wrapper dir cleanup
	auto stepOutDir = buildPath(root, "antigravity-cli", "brain", "0bfb03cc-ed8e-4e9e-9dc4-2d72f5760e37",
		".system_generated", "steps", "9");
	mkdirRecurse(stepOutDir);
	auto stepOutFile = buildPath(stepOutDir, "output.txt");
	write(stepOutFile, "Command exited with code 3.\n\nCommand output:\nfull untruncated payload\n");
	auto staleWrapperUri = "file://" ~ buildPath(root, "cydo-sessions", "task-1-deleted",
		"antigravity-cli", "brain", "0bfb03cc-ed8e-4e9e-9dc4-2d72f5760e37", ".system_generated", "steps", "9",
		"output.txt");
	auto truncMsg = "Created At: t\nCompleted At: t\n"
		~ "The tool's output was truncated due to being too long. You can find the full output in a file at "
		~ staleWrapperUri ~ ".\n\nHere is a preview:\nshort\n";
	bool recHasCode;
	int recCode;
	auto recOut = stripAgyToolOutputHeader(truncMsg, "run_command", recHasCode, recCode);
	assert(recHasCode && recCode == 3 && recOut == "full untruncated payload\n");

	// a command's output cannot make cydo read an arbitrary file through the same sentence
	auto outsideFile = buildPath(root, "outside.txt");
	write(outsideFile, "private");
	auto forged = "The tool's output was truncated due to being too long. You can find the full output in a file at file://"
		~ outsideFile ~ ".\n";
	assert(!stripAgyToolOutputHeader(forged, "run_command", recHasCode, recCode).canFind("private"));

	// background run_command task id extraction and SYSTEM_MESSAGE completion parsing
	assert(extractAgyBackgroundTaskId(
		"Tool is running as a background task with task id: conv-1/task-42\nTask logs are available at: file:///x\n")
		== "conv-1/task-42");
	assert(extractAgyBackgroundTaskId("ordinary command output") is null);

	string parsedBgId, parsedBgBody;
	auto bgNotice = "The following is a <SYSTEM_MESSAGE> not actually sent by the user.\n\n"
		~ "<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-01T16:19:31Z sender=conv-1/task-42 "
		~ "priority=MESSAGE_PRIORITY_HIGH content=Task id \"conv-1/task-42\" finished with result:\n"
		~ "Command exited with code 0.\n\nCommand output:\nbuild succeeded\n\n"
		~ "Log: file:///work/task-42.log\n</SYSTEM_MESSAGE>";
	assert(parseAgyBackgroundTaskCompletion(bgNotice, parsedBgId, parsedBgBody));
	assert(parsedBgId == "conv-1/task-42");
	bool bgHasCode;
	int bgCode;
	assert(stripAgyToolOutputHeader(parsedBgBody, "run_command", bgHasCode, bgCode) == "build succeeded\n");
	assert(bgHasCode && bgCode == 0);
	// unrecognized SYSTEM_MESSAGE format returns false so caller keeps full text
	assert(!parseAgyBackgroundTaskCompletion("<SYSTEM_MESSAGE>unrecognized format</SYSTEM_MESSAGE>",
		parsedBgId, parsedBgBody));

	// usage json parser extracts both gemini and third-party 5h and weekly buckets
	auto sampleUsageJson = `{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[`
		~ `{"name":"Gemini Models","buckets":[`
		~ `{"id":"gemini-weekly","window":"weekly","remaining_fraction":0.85,"reset_time":"2026-11-06T06:06:31Z"},`
		~ `{"id":"gemini-5h","window":"5h","remaining_fraction":0.40,"reset_time":"2026-10-30T11:06:31Z"}]},`
		~ `{"name":"Claude and GPT models","buckets":[`
		~ `{"id":"3p-weekly","window":"weekly","remaining_fraction":0.50,"reset_time":"2026-11-06T07:17:29Z"},`
		~ `{"id":"3p-5h","window":"5h","remaining_fraction":0,"reset_time":"2026-10-30T12:17:29Z"}]}]}}}`;
	auto qSnap = parseAgyUsageOutput(sampleUsageJson);
	assert(qSnap.gemini.found && qSnap.thirdParty.found);
	assert(qSnap.gemini.fiveHourUtilization > 59.9 && qSnap.gemini.fiveHourUtilization < 60.1);
	assert(qSnap.gemini.weeklyUtilization > 14.9 && qSnap.gemini.weeklyUtilization < 15.1);
	assert(qSnap.thirdParty.fiveHourUtilization > 99.9);
	assert(qSnap.thirdParty.weeklyUtilization > 49.9 && qSnap.thirdParty.weeklyUtilization < 50.1);
	assert(qSnap.gemini.fiveHourReset > 0 && qSnap.thirdParty.fiveHourReset > 0);

	// model setting changes and persisted session model lookup preserve partner vs Gemini family
	assert(canonicalAgyModelId("gemini-4-argon") == "gemini-4-argon-medium");
	assert(canonicalAgyModelId("claude-opus-5-5", "high") == "claude-opus-5-5-high");
	assert(canonicalAgyModelId("gpt-oss-120b", "high") == "gpt-oss-120b-medium");
	assert(agyDisplayModelToSlug("Claude Opus 5.5 (High)") == "claude-opus-5-5-high");
	assert(agyDisplayModelToSlug("Gemini 3.8 Flash (Low)") == "gemini-3.8-flash-low");
	assert(agyDisplayModelToSlug("GPT-OSS 120B (Medium)") == "gpt-oss-120b-medium");

	auto settingChangeInput = "<USER_REQUEST>\nhi\n</USER_REQUEST>\n"
		~ "<USER_SETTINGS_CHANGE>\n"
		~ "The user changed setting `Model Selection` from None to Claude Opus 5.5 (High). No need to comment on this change.\n"
		~ "</USER_SETTINGS_CHANGE>";
	assert(parseAgyModelSettingChange(settingChangeInput) == "claude-opus-5-5-high");

	auto modelCid = "0bfb03cc-ed8e-4e9e-9dc4-2d72f5760e37";
	auto modelTranscriptPath = AgyAgent.transcriptFullPath(root, modelCid);
	mkdirRecurse(dirName(modelTranscriptPath));
	write(modelTranscriptPath,
		`{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","content":"<USER_REQUEST>\nhi\n</USER_REQUEST>\n<USER_SETTINGS_CHANGE>\nThe user changed setting ` ~ "`Model Selection`" ~ ` from None to Claude Opus 5.5 (High). No need to comment.\n</USER_SETTINGS_CHANGE>"}` ~ "\n"
		~ `{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","content":"hello"}` ~ "\n");
	auto agyProfile = NativeHistoryProfile(AgentDriver.agy, root);
	assert(agent.persistedSessionModel(modelCid, agyProfile) == "claude-opus-5-5-high");

	agent.resetHistoryReplay(modelTranscriptPath);
	auto initWithModel = agent.translateHistoryLine(
		`{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","content":"<USER_REQUEST>\nhi\n</USER_REQUEST>\n<USER_SETTINGS_CHANGE>\nThe user changed setting ` ~ "`Model Selection`" ~ ` from None to Claude Opus 5.5 (High). No need to comment.\n</USER_SETTINGS_CHANGE>"}`, 1);
	assert(initWithModel.length == 2);
	assert(initWithModel[0].translated.canFind(`"model":"claude-opus-5-5-high"`));
	auto switchTurn = agent.translateHistoryLine(
		`{"step_index":2,"source":"USER_EXPLICIT","type":"USER_INPUT","content":"<USER_REQUEST>\nnext\n</USER_REQUEST>\n<USER_SETTINGS_CHANGE>\nThe user changed setting ` ~ "`Model Selection`" ~ ` from Claude Opus 5.5 (High) to Gemini 3.8 Flash (Low). No need to comment.\n</USER_SETTINGS_CHANGE>"}`, 2);
	assert(switchTurn.length == 2);
	assert(switchTurn[0].translated.canFind(`"item_type":"user_message"`));
	assert(switchTurn[1].translated.canFind(`"type":"session/metadata"`)
		&& switchTurn[1].translated.canFind(`"model":"gemini-3.8-flash-low"`));
}

unittest
{
	import cydo.foundation.testing : TestDir;

	// a task's wrapper is stable and rebuilt in place; stale dirs are swept
	auto scratch = TestDir("agy-wrapper");
	auto root = scratch.path;
	mkdirRecurse(buildPath(root, "antigravity-cli", "brain"));
	auto legacy = buildPath(root, "cydo-sessions", "task-7-" ~ randomUUID().toString());
	mkdirRecurse(buildPath(legacy, "scratch"));
	write(buildPath(legacy, "scratch", "left.txt"), "x");

	SessionConfig cfg;
	cfg.appendSystemPrompt = "first prompt";
	auto wDir = prepareAgyWrapperDir(root, "task-7", 7, cfg, false, true);
	assert(wDir == buildPath(root, "cydo-sessions", "task-7"));
	assert(!exists(legacy));
	assert(isSymlink(buildPath(wDir, "antigravity-cli")));

	// what agy or the model made in the wrapper survives a rebuild; cydo's config is replaced
	mkdirRecurse(buildPath(wDir, "scratch", "tmp"));
	write(buildPath(wDir, "scratch", "tmp", "work.txt"), "kept");
	cfg.appendSystemPrompt = "second prompt";
	assert(prepareAgyWrapperDir(root, "task-7", 7, cfg, false, true) == wDir);
	assert(readText(buildPath(wDir, "scratch", "tmp", "work.txt")) == "kept");
	assert(readText(buildPath(wDir, "config", "rules", "zz-cydo-system-01.md")).endsWith("second prompt"));
	assert(isSymlink(buildPath(wDir, "antigravity-cli")));
	assert(exists(buildPath(root, "antigravity-cli", "brain")));
}

unittest
{
	// a repaired result waits for the next session until a user message follows it
	auto repairedLine = `{"step_index":5,"source":"MODEL","type":"GENERIC","status":"DONE","content":"switched to review","`
		~ agyRepairedResultMark ~ `":true}`;
	auto transcript = `{"step_index":4,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"go"}` ~ "\n"
		~ repairedLine ~ "\n";
	auto note = agyInterruptedResultNote(transcript);
	assert(note !is null && note.canFind("switched to review"));
	assert(agyInterruptedResultNote(transcript
		~ `{"step_index":6,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"next"}` ~ "\n") is null);
	assert(agyInterruptedResultNote(`{"step_index":0,"type":"USER_INPUT","content":"a"}` ~ "\n") is null);
}
