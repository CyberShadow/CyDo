module cydo.agent.drivers.agy_subagents;

import std.algorithm : max, min;
import std.exception : enforce;
import std.file : SpanMode, dirEntries, exists, readText;
import std.path : baseName, buildPath, stripExtension;
import std.stdio : File, KeepTerminator;
import std.typecons : Nullable, nullable;

import cydo.agent.contract : ResourceDiscovery, TaskResource;
import cydo.foundation.json : JSONOptional, JSONPartial, jsonParse, toJson;
import cydo.foundation.text.jsonl : completeJsonlPrefix;
import cydo.protocol : ContentBlock, ItemStartedEvent, TaskResourceKind, TranslatedEvent,
	parseIso8601Timestamp;

@JSONPartial
struct AgySubagentDescriptor
{
	@JSONPartial static struct Descriptor
	{
		string typeName;
		@JSONOptional string role;
	}
	string conversationId;
	Descriptor subagentDescriptor;
	string state;
	int spawnStepIndex;
}

@JSONPartial
private struct AgyInboxMessage
{
	@JSONPartial static struct SourceMetadata
	{
		@JSONPartial static struct Tool
		{
			@JSONPartial static struct ToolCall
			{
				string id;
				string name;
			}
			string conversationId;
			ToolCall toolCall;
		}
		@JSONOptional Tool tool;
	}
	string recipient;
	string content;
	string timestamp;
	@JSONOptional SourceMetadata sourceMetadata;
}

private struct AgyDescriptorEdge
{
	string parent;
	AgySubagentDescriptor descriptor;
	string rawDescriptor;
}

struct AgySubagentEdge
{
	string parent;
	AgySubagentDescriptor descriptor;
	string rawDescriptor;
	string toolUseId;
	long createdAt;
	long lastActive;
}

private string agyGeneratedPath(string profileRoot, string conversationId, string[] parts...)
{
	return buildPath([profileRoot, "brain", conversationId, ".system_generated"] ~ parts);
}

private AgySubagentDescriptor parseAgyDescriptor(string path, string raw)
{
	auto descriptor = jsonParse!AgySubagentDescriptor(raw);
	enforce(descriptor.conversationId == stripExtension(baseName(path)),
		"Antigravity subagent conversationId does not match descriptor filename: " ~ path);
	return descriptor;
}

private struct AgyLaunchMessage
{
	AgyInboxMessage message;
	string raw;
}

private AgyLaunchMessage findAgyLaunchMessage(string directory, string child, string expectedParent)
{
	AgyLaunchMessage launch;
	foreach (entry; dirEntries(directory, "*.json", SpanMode.shallow))
	{
		if (!entry.isFile || baseName(entry.name) == "read.json")
			continue;
		auto raw = readText(entry.name);
		auto message = jsonParse!AgyInboxMessage(raw);
		auto tool = message.sourceMetadata.tool;
		if (message.recipient != child || tool.conversationId != expectedParent
			|| tool.toolCall.name != "invoke_subagent")
			continue;
		enforce(launch.raw is null, "Duplicate Antigravity launch messages for " ~ child);
		enforce(tool.toolCall.id.length > 0, "Antigravity launch message omitted tool call ID for " ~ child);
		launch = AgyLaunchMessage(message, raw);
	}
	return launch;
}

private long agySubagentLastActive(string profileRoot, string child, long createdAt)
{
	@JSONPartial static struct Row
	{
		string created_at;
	}

	auto path = agyGeneratedPath(profileRoot, child, "logs", "transcript_full.jsonl");
	auto lastActive = createdAt;
	if (exists(path))
	{
		auto transcript = File(path, "r");
		foreach (record; transcript.byLine(KeepTerminator.yes))
		{
			auto line = completeJsonlPrefix(record);
			if (!line.length)
				break;
			auto row = jsonParse!Row(line);
			lastActive = max(lastActive, parseIso8601Timestamp(row.created_at).stdTime);
		}
	}
	return lastActive;
}

private AgyDescriptorEdge[] readAgyDescriptorEdges(string profileRoot, string parent)
{
	auto directory = agyGeneratedPath(profileRoot, parent, "subagents");
	AgyDescriptorEdge[] edges;
	if (exists(directory))
		foreach (entry; dirEntries(directory, "*.json", SpanMode.shallow))
		{
			if (!entry.isFile)
				continue;
			auto raw = readText(entry.name);
			edges ~= AgyDescriptorEdge(parent, parseAgyDescriptor(entry.name, raw), raw);
		}
	return edges;
}

private Nullable!AgySubagentEdge readPublishedAgySubagent(string profileRoot, const ref AgyDescriptorEdge edge)
{
	auto child = edge.descriptor.conversationId;
	auto directory = agyGeneratedPath(profileRoot, child, "messages");
	// agy publishes the descriptor before atomically renaming the launch message.
	if (!exists(directory))
		return Nullable!AgySubagentEdge.init;
	auto launch = findAgyLaunchMessage(directory, child, edge.parent);
	if (launch.raw is null)
		return Nullable!AgySubagentEdge.init;
	auto createdAt = parseIso8601Timestamp(launch.message.timestamp).stdTime;
	return nullable(AgySubagentEdge(edge.parent, edge.descriptor, edge.rawDescriptor,
		launch.message.sourceMetadata.tool.toolCall.id, createdAt, agySubagentLastActive(profileRoot, child, createdAt)));
}

AgySubagentEdge[] readAgySubagentEdges(string profileRoot, string parent)
{
	AgySubagentEdge[] edges;
	foreach (ref descriptor; readAgyDescriptorEdges(profileRoot, parent))
	{
		auto edge = readPublishedAgySubagent(profileRoot, descriptor);
		if (!edge.isNull)
			edges ~= edge.get;
	}
	return edges;
}

private AgyDescriptorEdge[] scanAgyDescriptorTree(string profileRoot, string root)
{
	AgyDescriptorEdge[] edges;
	bool[string] visited = [root: true];
	auto parent = root;
	for (size_t next; ; ++next)
	{
		foreach (edge; readAgyDescriptorEdges(profileRoot, parent))
		{
			auto child = edge.descriptor.conversationId;
			enforce(child !in visited, "Antigravity subagent tree revisited " ~ child);
			visited[child] = true;
			edges ~= edge;
		}
		if (next == edges.length)
			return edges;
		parent = edges[next].descriptor.conversationId;
	}
}

// Descriptors prove membership. Discovery requires a published launch for every edge in the path.
AgySubagentEdge[] scanAgySubagentTree(string profileRoot, string root)
{
	AgySubagentEdge[] edges;
	bool[string] published = [root: true];
	foreach (ref descriptor; scanAgyDescriptorTree(profileRoot, root))
	{
		if (descriptor.parent !in published)
			continue;
		auto edge = readPublishedAgySubagent(profileRoot, descriptor);
		if (!edge.isNull)
		{
			published[edge.get.descriptor.conversationId] = true;
			edges ~= edge.get;
		}
	}
	return edges;
}

string findAgySubagentParent(string profileRoot, string root, string child)
{
	foreach (ref edge; scanAgyDescriptorTree(profileRoot, root))
		if (edge.descriptor.conversationId == child)
			return edge.parent;
	return null;
}

bool[string] agyChildConversationIds(string profileRoot)
{
	auto brain = buildPath(profileRoot, "brain");
	bool[string] children;
	foreach (parent; dirEntries(brain, SpanMode.shallow))
	{
		if (!parent.isDir)
			continue;
		foreach (edge; readAgyDescriptorEdges(profileRoot, baseName(parent.name)))
			children[edge.descriptor.conversationId] = true;
	}
	return children;
}

TranslatedEvent[] readAgyOpeningPrompt(string profileRoot, string child, string expectedParent)
{
	auto launch = findAgyLaunchMessage(agyGeneratedPath(profileRoot, child, "messages"), child, expectedParent);
	enforce(launch.raw !is null, "Missing Antigravity launch message for " ~ child ~ " from " ~ expectedParent);
	auto content = launch.message.content;
	if (!content.length)
		return null;
	ItemStartedEvent prompt;
	prompt.item_id = "agy-opening-prompt";
	prompt.item_type = "user_message";
	prompt.text = content;
	prompt.content = [ContentBlock("text", content)];
	prompt.is_replay = true;
	return [TranslatedEvent(toJson(prompt), launch.raw)];
}

ResourceDiscovery edgeDiscovery(const ref AgySubagentEdge edge, string root)
{
	auto child = edge.descriptor.conversationId;
	auto descriptor = edge.descriptor.subagentDescriptor;
	auto title = descriptor.role.length ? descriptor.role : descriptor.typeName;
	ResourceDiscovery discovery;
	discovery.resource = TaskResource(TaskResourceKind.agy_subagent, child);
	discovery.parentId = edge.parent == root ? null : edge.parent;
	discovery.title = title.length ? title : child[0 .. min(8, child.length)];
	discovery.toolUseId = edge.toolUseId;
	discovery.discoverySource = edge.rawDescriptor;
	discovery.createdAt = edge.createdAt;
	discovery.lastActive = edge.lastActive;
	return discovery;
}
