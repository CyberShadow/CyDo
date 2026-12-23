module cydo.agent.drivers.copilot_translate;

import core.lifetime : move;

import std.algorithm : any, canFind, startsWith;
import std.exception : enforce;
import std.typecons : Nullable;
import cydo.foundation.json : isOwnedJson, JSONFragment, JSONOptional, JSONPartial, jsonParse, toJson;
import ae.utils.vec : Vec;
import ae.utils.promise : Promise;
import cydo.agent.contract : ResourceDiscovery, TaskResource;
import cydo.agent.sdk : SdkEvent;
import cydo.agent.session : AgentSubmissionReceipt;
import cydo.agent.session_output : SessionOutput;
import cydo.foundation.system.framing : ParsedSystemFraming, tryParseSystemFraming;
import cydo.foundation.system.known_messages : isHarnessFramed, KnownSystemMessageKind, KnownSystemMessageMatch,
	systemMessageSubject, tryKnownSystemMessageMatch;
import cydo.protocol : AgentNoticeEvent, CompactMetadata, ContentBlock, CydoMeta, HistoryBoundary, HistoryBoundaryKind,
	ItemCompletedEvent, ItemDeltaEvent, ItemResultEvent, ItemStartedEvent, ProcessStderrEvent,
	SessionCompactedEvent, SessionContextUsageEvent, SessionInitEvent, SessionMetadataEvent, TaskDiagnosticSeverity, TaskResourceKind, TaskStartedEvent, TaskNotificationEvent, TaskUpdatedEvent,
	TranslatedEvent, TurnEndReason, TurnResultEvent, TurnStopEvent,
	UsageInfo, makeUnrecognizedEvent, markdownLiteral, parseIso8601Timestamp;

package(cydo.agent):

@JSONPartial struct CopilotAttachment
{
	string type;
	@JSONOptional string data;
	@JSONOptional string mimeType;
}

@JSONPartial struct CpModelChange { string newModel; }
@JSONPartial struct CpSubagentCompletion { bool cancelled; }

@JSONPartial struct CpUserMsgData
{
	string content;
	@JSONOptional string messageId;
	@JSONOptional CopilotAttachment[] attachments;
	string delivery;
}

@JSONPartial struct CpDelta
{
	string messageId;
	string reasoningId;
	string deltaContent;
}

@JSONPartial struct CpCompactionStart
{
	string trigger;
	string compactionAttemptId;
}

@JSONPartial struct CpCompactionComplete
{
	bool success;
	string trigger;
	int preCompactionTokens;
	string outcome;
	string error;
	string compactionAttemptId;
}

bool hasCorrectionSubject(string text)
{
	ParsedSystemFraming framing;
	KnownSystemMessageMatch match;
	return tryParseSystemFraming(text, framing)
		&& tryKnownSystemMessageMatch(framing.subject, match, true)
		&& match.kind == KnownSystemMessageKind.abortedToolCallCorrection;
}

bool isImportedCorrection(const CpUserMsgData message)
{
	return !message.messageId.length && hasCorrectionSubject(message.content);
}

enum copilotTextItemPrefix = "cp-text-";

// Copilot 1.0.9 stored child attribution in the payload instead of the envelope.
string historicalParentToolCallId(SdkEvent event)
{
	if (event.agentId.length || event.data.type != event.data.Type.object || "parentToolCallId" !in event.data)
		return null;
	return event.data["parentToolCallId"].deserializeTo!string;
}

bool isCopilotRootEvent(SdkEvent event)
{
	return !event.agentId.length && !historicalParentToolCallId(event).length;
}

final class CopilotAgentScopes
{
	struct Invocation
	{
		string toolCallId;
		string parentAgentId;
		string title;
		string executionMode;
		long startedAt;
		long lastActive;
	}

	static assert(isOwnedJson!Invocation);

	private Invocation[string] invocations;

	static string scopeOf(SdkEvent event) { return event.agentId; }

	void observe(SdkEvent event)
	{
		const agent = scopeOf(event);
		if (!agent.length)
			return;
		const time = event.timestamp.length ? parseIso8601Timestamp(event.timestamp).stdTime : 0;
		if (event.type != "subagent.started")
		{
			if (auto entry = agent in invocations)
				entry.lastActive = time;
			return;
		}
		@JSONPartial static struct Start
		{
			string toolCallId;
			string parentId;
			string agentDisplayName;
			string agentDescription;
			string agentName;
			string executionMode;
		}
		const start = jsonParse!Start(event.data.toJson());
		enforce(start.toolCallId.length, "Copilot subagent has no invoking tool call: " ~ agent);
		enforce(agent !in invocations, "Copilot repeated subagent start: " ~ agent);
		enforce(!start.parentId.length || start.parentId in invocations,
			"Copilot subagent has an unknown parent: " ~ start.parentId);
		string title = start.agentDisplayName;
		if (!title.length)
			title = start.agentDescription;
		if (!title.length)
			title = start.agentName;
		invocations[agent] = Invocation(start.toolCallId, start.parentId, title, start.executionMode, time, time);
	}

	const(Invocation)* invocation(string agent) const { return agent in invocations; }

	string[] pruneInvocations(const bool[string] retained)
	{
		string[] removed;
		foreach (agent; invocations.keys)
			if (agent !in retained)
			{
				invocations.remove(agent);
				removed ~= agent;
			}
		return removed;
	}

	ResourceDiscovery resource(string agent) const
	{
		auto entry = invocation(agent);
		return ResourceDiscovery(TaskResource(TaskResourceKind.copilot_subagent, agent),
			parentId: entry.parentAgentId, title: entry.title, toolUseId: entry.toolCallId);
	}

	ResourceDiscovery[] resources() const
	{
		ResourceDiscovery[] result;
		foreach (agent, entry; invocations)
		{
			auto discovery = resource(agent);
			discovery.createdAt = entry.startedAt;
			discovery.lastActive = entry.lastActive;
			result ~= discovery;
		}
		return result;
	}

	string agentForToolCall(string toolUseId) const
	{
		foreach (agent, entry; invocations)
			if (entry.toolCallId == toolUseId)
				return agent;
		return null;
	}

	bool isDescendant(string agent, string projectionAgent) const
	{
		while (auto entry = invocation(agent))
		{
			if (entry.parentAgentId == projectionAgent)
				return true;
			agent = entry.parentAgentId;
		}
		return false;
	}
}

// Every scope shares one durable parent chain, and Copilot can deliver an
// ancestor after its descendants. The tip is the latest event of the
// projection's own scope.
private struct CopilotDurableChain
{
	private struct Link { string parent; bool own; }

	SdkEvent tip;
	private Link[string] links;
	private bool[string] awaited; // Named as a parent, but not delivered yet.

	void advance(SdkEvent event, bool own)
	{
		links[event.id] = Link(event.parentId, own);
		// Only an awaited event can precede the tip. This spares the ordinary
		// event a walk over the whole chain.
		const late = awaited.remove(event.id);
		if (event.parentId.length && event.parentId !in links)
			awaited[event.parentId] = true;
		if (own && !(late && precedes(event.id, tip.id)))
			tip = event;
	}

	bool precedes(string ancestor, string descendant) const
	{
		while (auto link = descendant in links)
		{
			if (link.parent == ancestor)
				return true;
			descendant = link.parent;
		}
		return false;
	}

	// The nearest event at or above `id` that no other scope is known to own.
	string ownPosition(string id) const
	{
		for (auto link = id in links; link && !link.own; link = id in links)
			id = link.parent;
		return id;
	}

	// Whether an idle naming `id` counts for the tip. Copilot can deliver an
	// idle before the event it names, so an undelivered position also counts
	// unless the walk up from the tip reaches it. Accepted limit: that walk
	// stops at the first undelivered event, so a stale idle naming an older
	// undelivered one beyond it is accepted.
	bool current(string id) const
	{
		const position = ownPosition(id);
		return position == tip.id || (position !in links && !precedes(position, tip.id));
	}
}

string[string] copilotOpenLaunches(SdkEvent[] journal, string systemKeyword)
{
	auto core = CopilotHistoryCore(new CopilotAgentScopes);
	core.systemKeyword = systemKeyword;
	foreach (event; journal)
		core.feed(event, true);
	return core.projectedLaunches;
}

struct CopilotHistoryCore
{
	private struct Item
	{
		string id;
		string parent;
		string input;
		TranslatedEvent lastDelta;
		bool complete;
		bool rowClosed;
	}

	private Item[] items;
	private string firstMessage;
	private CopilotAgentScopes scopes;
	private string projectionAgent;
	private string resultText;
	private string lastRootEnd;
	private bool lastRootStopAnchorable;
	private CopilotDurableChain chain;
	private string subTurnStart;
	private string[string] projectedLaunches;
	private enum RunOpening { closed, prompt, notification, agentTurn }
	private RunOpening runOpening;
	private bool aborted;
	private bool agentTurnFinal;
	private string openingId;
	string systemKeyword;
	string model;

	this(CopilotAgentScopes scopes, string projectionAgent = null)
	{
		this.scopes = scopes;
		this.projectionAgent = projectionAgent;
	}

	void adoptLaunches(string[string] launches)
	{
		assert(!chain.tip.id.length && !projectedLaunches.length);
		projectedLaunches = launches.dup;
	}

	private string openWrapper(string agent)
	{
		if (!scopes.isDescendant(agent, projectionAgent))
			return null;
		const parent = scopes.invocation(agent).toolCallId;
		for (; agent != projectionAgent; agent = scopes.invocation(agent).parentAgentId)
		{
			const wrapper = findItem(scopes.invocation(agent).toolCallId);
			if (!wrapper || wrapper.complete)
				return null;
		}
		return parent;
	}

	private static TranslatedEvent[] unknownAgent(SdkEvent event, TranslatedEvent source)
	{
		source.translated = makeUnrecognizedEvent("unknown copilot agent: " ~ event.agentId ~ " (" ~ event.type ~ ")");
		return [source];
	}

	// An event can arrive with no run open, such as after the idle that ended it.
	private static TranslatedEvent[] outsideRun(SdkEvent event)
	{
		auto source = translatedSource(event);
		source.translated = makeUnrecognizedEvent("copilot event outside a run: " ~ event.type);
		return [source];
	}

	bool runOpen() const { return runOpening != RunOpening.closed; }
	string runOpeningId() const { return openingId; }
	string lastDurableId() const { return chain.tip.id; }

	TranslatedEvent[] feed(SdkEvent event, bool replay = false)
	{
		assert(!event.ephemeral, "Copilot durable history contains an ephemeral event");
		scopes.observe(event);
		return project(event, replay);
	}

	TranslatedEvent[] project(SdkEvent event, bool replay = false)
	{
		const agent = CopilotAgentScopes.scopeOf(event);
		const own = agent == projectionAgent;
		string parent = historicalParentToolCallId(event);
		const advancesOwnTip = own && !parent.length;
		if (!projectionAgent.length)
			chain.advance(event, advancesOwnTip);
		else if (advancesOwnTip)
			chain.tip = event;
		auto source = translatedSource(event);
		TranslatedEvent[] rows;
		switch (event.type)
		{
			case "subagent.started":
				const wrapper = openWrapper(agent);
				if (!wrapper.length)
					return null;
				auto invocation = scopes.invocation(agent);
				if (!invocation.executionMode.length)
					return null;
				projectedLaunches[agent] = wrapper;
				return [withEvent(source, TaskStartedEvent(task_id: agent, tool_use_id: wrapper,
					is_backgrounded: invocation.executionMode != "sync"))];
			case "subagent.completed":
				const cancelled = event.data.deserializeTo!CpSubagentCompletion().cancelled;
				if (projectionAgent.length && own)
				{
					aborted = aborted || cancelled;
					return endOpenRun(source);
				}
				return finishLaunch(source, agent, cancelled ? "killed" : "completed");
			case "subagent.failed":
				if (projectionAgent.length && own)
				{
					@JSONPartial static struct Failure { string error; }
					return endOpenRun(source, true, event.data.deserializeTo!Failure().error);
				}
				return finishLaunch(source, agent, "failed");
			default:
				break;
		}
		if (!own)
		{
			if (!projectionAgent.length && agent.length && !scopes.invocation(agent))
				return unknownAgent(event, source);
			parent = openWrapper(agent);
			if (!parent.length)
				return null;
		}
		if (parent.length)
		{
			switch (event.type)
			{
				case "user.message":
				case "assistant.turn_start":
				case "abort":
				case "session.model_change":
				case "session.error":
				case "session.warning":
				case "system.notification":
					return null;
				default:
					break;
			}
		}

		if (event.type == "user.message")
		{
			const message = jsonParse!CpUserMsgData(event.data.toJson());
			auto user = ItemStartedEvent(item_id: "cp-user-" ~ event.id, item_type: "user_message",
				content: [ContentBlock("text", message.content)], uuid: event.id,
				is_steering: projectionAgent.length && message.delivery == "queued");
			foreach (ref attachment; message.attachments)
				if (attachment.type == "blob" && attachment.mimeType.startsWith("image/"))
					user.content ~= ContentBlock(type: "image", data: attachment.data, media_type: attachment.mimeType);
			if (isImportedCorrection(message))
			{
				user.is_meta = true;
				user.meta = [CydoMeta(systemMessageSubject(KnownSystemMessageKind.abortedToolCallCorrection))];
				return [withEvent(source, user)];
			}
			else
			{
				rows = endOpenRun(source);
				runOpening = RunOpening.prompt;
				openingId = event.id;
				if (!projectionAgent.length
					&& (!isHarnessFramed(systemKeyword, message.content) || hasCorrectionSubject(message.content)))
					user.history_boundary = HistoryBoundary(event.id, HistoryBoundaryKind.user);
			}
			rows ~= withEvent(source, user);
			return rows;
		}
		switch (event.type)
		{
			case "system.notification":
				enforce(event.id.length, "Copilot system notification has no event ID");
				@JSONPartial static struct Notification { string content; }
				const notification = jsonParse!Notification(event.data.toJson());
				if (!runOpen)
					runOpening = RunOpening.notification;
				return [withEvent(source, ItemStartedEvent(item_id: "cp-user-" ~ event.id,
					item_type: "user_message", content: [ContentBlock("text", notification.content)],
					uuid: event.id, is_meta: true, is_synthetic: true))];
			case "assistant.turn_start":
				if (projectionAgent.length)
				{
					if (!runOpen)
					{
						runOpening = RunOpening.agentTurn;
						openingId = event.id;
					}
					agentTurnFinal = false;
				}
				if (!runOpen)
					return outsideRun(event);
				subTurnStart = event.id;
				aborted = false;
				break;
			case "abort":
				if (!chain.precedes(event.id, subTurnStart))
					aborted = runOpen;
				break;
			case "assistant.message":
			case "assistant.reasoning":
				const message = jsonParse!Message(event.data.toJson());
				const reasoning = event.type == "assistant.reasoning";
				if (!runOpen)
					return outsideRun(event);
				if (reasoning)
					return completeReasoning(event, message, parent);
				if (!parent.length && !firstMessage.length)
					firstMessage = event.id;
				if ((replay || projectionAgent.length) && message.reasoningText.length)
				{
					enforce(message.messageId.length, "Copilot assistant reasoning text has no message ID");
					rows ~= completeItem(source, "cp-think-msg-" ~ message.messageId,
						"thinking", parent, message.reasoningText);
				}
				if (projectionAgent.length && own)
					agentTurnFinal = !message.toolRequests.length;
				if (message.content.length)
				{
					assert(message.messageId.length, "Copilot assistant item has no durable ID");
					rows ~= completeItem(source, copilotTextItemPrefix ~ message.messageId,
						"text", parent, message.content);
					if (!parent.length)
						resultText = message.content;
				}
				return rows;
			case "tool.execution_start":
				if (!runOpen)
					return outsideRun(event);
				return startTool(source, event, parent);
			case "tool.execution_complete":
				return completeTool(source, event);
			case "assistant.turn_end":
				if (parent.length)
					return closeRow(source, parent, event.id);
				if (projectionAgent.length && agentTurnFinal)
					return endOpenRun(source);
				lastRootEnd = event.id;
				return closeSubTurn(source, event.id);
			case "session.start":
				@JSONPartial static struct Context { string cwd; }
				@JSONPartial static struct Start { string sessionId; string selectedModel; Context context; }
				const start = jsonParse!Start(event.data.toJson());
				rows ~= withEvent(source, SessionInitEvent(
					session_id: start.sessionId.length ? start.sessionId : event.id,
					model: start.selectedModel, cwd: start.context.cwd,
					permission_mode: "dangerously-skip-permissions", agent: "copilot"));
				break;
			case "session.model_change":
				rows ~= withEvent(source, SessionMetadataEvent(model: event.data.deserializeTo!CpModelChange().newModel));
				break;
			case "session.compaction_start":
				if (event.data.deserializeTo!CpCompactionStart().trigger == "manual")
					return endOpenRun(source);
				break;
			case "session.compaction_complete":
				const complete = event.data.deserializeTo!CpCompactionComplete();
				if (complete.success)
					rows ~= withEvent(source, SessionCompactedEvent(uuid: event.id,
						compact_metadata: CompactMetadata(complete.trigger.length ? complete.trigger : "auto",
							complete.preCompactionTokens)));
				else if (complete.outcome != "cancelled")
					rows ~= withEvent(source, AgentNoticeEvent(uuid: event.id,
						severity: TaskDiagnosticSeverity.warning, subject: "Copilot compaction failed",
						body: markdownLiteral(complete.error)));
				break;
			case "session.warning":
				rows ~= sessionWarning(event, source);
				break;
			case "session.error":
				rows ~= withEvent(source, AgentNoticeEvent(uuid: event.id,
					severity: TaskDiagnosticSeverity.error, subject: "Copilot error",
					body: markdownLiteral(sessionErrorMessage(event))));
				break;
			case "assistant.message_delta":
			case "assistant.reasoning_delta":
			case "assistant.message_start":
			case "assistant.streaming_delta":
			case "assistant.tool_call_delta":
			case "assistant.usage":
			case "assistant.idle":
			case "session.idle":
				assert(false, "Copilot persisted a transient event: " ~ event.type);
			default:
				rows = ignored(event);
				break;
		}
		return rows;
	}

	private TranslatedEvent[] finishLaunch(TranslatedEvent source, string agent, string status)
	{
		auto wrapper = agent in projectedLaunches;
		if (wrapper is null)
			return null;
		auto row = withEvent(source, TaskNotificationEvent(task_id: agent, tool_use_id: *wrapper, status: status));
		projectedLaunches.remove(agent);
		return [row];
	}

	@JSONPartial private static struct Message
	{
		string messageId;
		string reasoningId;
		string content;
		string reasoningText;
		JSONFragment[] toolRequests;
	}

	TranslatedEvent[] completeReasoning(SdkEvent event)
	{
		const message = jsonParse!Message(event.data.toJson());
		return completeReasoning(event, message, historicalParentToolCallId(event));
	}

	TranslatedEvent[] feedDescendantEphemeral(SdkEvent event)
	{
		assert(event.ephemeral && event.agentId.length);
		if (event.type == "subagent.completed" || event.type == "subagent.failed")
			return null;
		if (!scopes.invocation(event.agentId))
			return unknownAgent(event, translatedSource(event));
		const parent = openWrapper(event.agentId);
		if (!parent.length)
			return null;
		switch (event.type)
		{
			case "assistant.message_delta":
				return streamText(event, parent);
			case "assistant.reasoning_delta":
				return streamReasoning(event, parent);
			case "assistant.reasoning":
				const message = jsonParse!Message(event.data.toJson());
				return completeReasoning(event, message, parent);
			case "session.usage_info":
			case "session.warning":
			case "session.error":
				return null;
			default:
				return ignored(event);
		}
	}

	private TranslatedEvent[] completeReasoning(SdkEvent event, const ref Message message, string parent)
	{
		if (!message.content.length)
			return null;
		if (!runOpen)
			return outsideRun(event);
		enforce(message.reasoningId.length, "Copilot reasoning item has no reasoning ID");
		return completeItem(translatedSource(event), "cp-think-" ~ message.reasoningId,
			"thinking", parent, message.content);
	}

	private TranslatedEvent[] completeItem(TranslatedEvent source, string id, string type, string parent, string text)
	{
		auto item = findItem(id);
		TranslatedEvent[] rows;
		if (!item)
		{
			rows ~= startItem(source, id, type, parent);
			item = &items[$ - 1];
		}
		enforce(!item.complete && item.parent == parent, "Invalid Copilot item completion: " ~ id);
		item.complete = true;
		item.lastDelta = TranslatedEvent.init;
		rows ~= withEvent(source, ItemCompletedEvent(item_id: id, text: text));
		return rows;
	}

	TranslatedEvent[] streamText(SdkEvent event, string parent = null)
	{
		const delta = jsonParse!CpDelta(event.data.toJson());
		assert(delta.messageId.length);
		return stream(event, copilotTextItemPrefix ~ delta.messageId, "text", delta,
			parent.length ? parent : historicalParentToolCallId(event));
	}

	TranslatedEvent[] streamReasoning(SdkEvent event, string parent = null)
	{
		const delta = jsonParse!CpDelta(event.data.toJson());
		assert(delta.reasoningId.length);
		return stream(event, "cp-think-" ~ delta.reasoningId, "thinking", delta,
			parent.length ? parent : historicalParentToolCallId(event));
	}

	bool ownsIdle(SdkEvent idle) const
	{
		assert(idle.ephemeral && idle.parentId.length, "Copilot idle has no durable parent");
		return runOpen && chain.current(idle.parentId);
	}

	TranslatedEvent[] endRun(SdkEvent idle)
	{
		return ownsIdle(idle) ? endOpenRun(translatedSource(idle)) : null;
	}

	TranslatedEvent[] finish()
	{
		return runOpen ? endOpenRun(translatedSource(chain.tip)) : null;
	}

	TranslatedEvent[] interruptRun()
	{
		return runOpen ? endOpenRun(translatedSource(chain.tip), false) : null;
	}

	private TranslatedEvent[] endOpenRun(TranslatedEvent source, bool completed = true, string error = null)
	{
		if (!runOpen)
			return null;
		subTurnStart = null;
		// A crash can leave a sub-turn without a native end event. Close its
		// rows, but leave them unanchored because there is no native cut point.
		TranslatedEvent[] rows;
		foreach (ref item; items)
			if (item.input.length && !item.complete)
			{
				rows ~= finishTool(source, item, true);
				rows ~= withEvent(source, ItemResultEvent(item_id: item.id,
					content: JSONFragment(toJson("")), is_error: true));
			}
		rows ~= closeSubTurn(source);
		items = null;
		if (completed)
		{
			auto result = withEvent(source, TurnResultEvent(subtype: error.length ? "error" : "success",
				is_error: error.length != 0, num_turns: 1, result: error.length ? error : resultText,
				usage: UsageInfo(0, 0),
				end_reason: aborted ? TurnEndReason.interrupted : TurnEndReason.unspecified));
			if (!projectionAgent.length && lastRootStopAnchorable && runOpening == RunOpening.prompt)
				result.turnBoundary = HistoryBoundary("through:" ~ lastRootEnd, HistoryBoundaryKind.agent_turn);
			rows ~= result;
		}
		lastRootEnd = null;
		lastRootStopAnchorable = false;
		resultText = null;
		runOpening = RunOpening.closed;
		openingId = null;
		agentTurnFinal = false;
		aborted = false;
		return rows;
	}

	private TranslatedEvent[] closeSubTurn(TranslatedEvent source, string endId = null)
	{
		TranslatedEvent[] rows;
		string[] nested;
		foreach (item; items)
			if (!item.rowClosed && item.parent.length && !nested.canFind(item.parent))
				nested ~= item.parent;
		foreach (scopeId; nested)
			rows ~= closeRow(source, scopeId);
		rows ~= closeRow(source, null, endId);
		firstMessage = null;
		return rows;
	}

	private Item* findItem(string id)
	{
		foreach (ref item; items)
			if (item.id == id)
				return &item;
		return null;
	}

	private TranslatedEvent startItem(TranslatedEvent source, string id, string type, string parent)
	{
		items ~= Item(id: id, parent: parent);
		return withEvent(source, ItemStartedEvent(item_id: id, item_type: type,
			parent_tool_use_id: parent));
	}

	private TranslatedEvent[] stream(SdkEvent event, string id, string type, const CpDelta delta, string parent)
	{
		assert(event.ephemeral);
		if (!runOpen)
			return outsideRun(event);
		auto source = translatedSource(event);
		auto item = findItem(id);
		TranslatedEvent[] rows;
		if (!item)
		{
			rows ~= startItem(source, id, type, parent);
			item = &items[$ - 1];
		}
		assert(!item.complete);
		item.lastDelta = source;
		if (delta.deltaContent.length)
			rows ~= withEvent(source, ItemDeltaEvent(item_id: id,
				delta_type: type == "text" ? "text_delta" : "thinking_delta", content: delta.deltaContent));
		return rows;
	}

	private TranslatedEvent[] startTool(TranslatedEvent source, SdkEvent event, string parent)
	{
		@JSONPartial static struct Tool
		{
			string toolCallId;
			string toolName;
			string mcpToolName;
			@JSONOptional string mcpServerName;
			JSONFragment arguments;
		}
		const tool = jsonParse!Tool(event.data.toJson());
		auto id = tool.toolCallId;
		assert(id.length && !findItem(id));
		auto name = tool.mcpToolName.length ? tool.mcpToolName : tool.toolName;
		auto input = tool.arguments.json.length ? tool.arguments.json.idup : "{}";
		items ~= Item(id: id, parent: parent, input: input);
		auto start = ItemStartedEvent(item_id: id, item_type: "tool_use", name: name,
			parent_tool_use_id: parent, input: JSONFragment(input));
		if (tool.mcpServerName.length)
		{
			start.tool_server = tool.mcpServerName;
			start.tool_source = "mcp";
		}
		else if (tool.toolName.startsWith("cydo-"))
		{
			start.name = tool.toolName[5 .. $];
			start.tool_server = "cydo";
			start.tool_source = "mcp";
		}
		TranslatedEvent[] rows = [withEvent(source, start)];
		bool emptyObject;
		try
		{
			auto arguments = jsonParse!(Nullable!(JSONFragment[string]))(input);
			emptyObject = !arguments.isNull && arguments.get.length == 0;
		}
		catch (Exception) {}
		if (!emptyObject)
			rows ~= withEvent(source, ItemDeltaEvent(item_id: id, delta_type: "input_json_delta", content: input));
		return rows;
	}

	private TranslatedEvent[] completeTool(TranslatedEvent source, SdkEvent event)
	{
		@JSONPartial static struct ToolError
		{
			string message;
			@JSONOptional string code;
			@JSONOptional JSONFragment remediation;
		}
		@JSONPartial static struct ToolProperties
		{
			@JSONOptional string promotion_trigger;
		}
		@JSONPartial static struct ToolTelemetry
		{
			@JSONOptional ToolProperties properties;
		}
		@JSONPartial static struct Completion
		{
			string toolCallId;
			@JSONOptional Nullable!bool success;
			JSONFragment result;
			@JSONOptional Nullable!ToolError error;
			@JSONOptional ToolTelemetry toolTelemetry;
		}
		const completion = jsonParse!Completion(event.data.toJson());
		auto item = findItem(completion.toolCallId);
		if (!item || item.complete)
			return null;
		assert(item.input.length);
		const failed = !completion.success.isNull && !completion.success.get;
		const content = failed && !completion.error.isNull
			? completion.error.get.message : extractResultText(completion.result);
		TranslatedEvent[] rows;
		if (completion.toolTelemetry.properties.promotion_trigger == "explicit")
		{
			const agent = scopes.agentForToolCall(item.id);
			if (agent in projectedLaunches)
				rows ~= withEvent(source, TaskUpdatedEvent(task_id: agent, is_backgrounded: true));
		}
		return rows ~ [
			finishTool(source, *item, failed),
			withEvent(source, ItemResultEvent(item_id: item.id,
				content: JSONFragment(toJson(content)),
				is_error: failed, tool_result: extractStructuredToolResult(completion.result))),
		];
	}

	private static TranslatedEvent finishTool(TranslatedEvent source, ref Item item, bool failed)
	{
		item.complete = true;
		return withEvent(source, ItemCompletedEvent(item_id: item.id,
			input: JSONFragment(item.input), is_error: failed));
	}

	private TranslatedEvent[] closeRow(TranslatedEvent source, string parent, string endId = null)
	{
		import std.algorithm : filter;
		import std.array : array;

		TranslatedEvent[] rows;
		bool hasItems, durable;
		foreach (ref item; items)
		{
			if (item.rowClosed || item.parent != parent)
				continue;
			item.rowClosed = true;
			hasItems = true;
			if (item.lastDelta.raw.length)
				rows ~= withEvent(item.lastDelta, ItemCompletedEvent(item_id: item.id));
			else
				durable = true;
		}
		if (hasItems)
		{
			auto stop = TurnStopEvent(model: model, parent_tool_use_id: parent);
			// A durable item is what makes this row exist on replay.
			if (!parent.length)
			{
				lastRootStopAnchorable = durable && endId.length != 0;
				if (lastRootStopAnchorable)
					stop.uuid = firstMessage.length ? firstMessage : endId;
			}
			assert(durable || !stop.uuid.length);
			rows ~= withEvent(source, stop);
			// Only unfinished tools can receive native events after their row closes.
			items = items.filter!(item => !item.rowClosed || (item.input.length && !item.complete)).array;
		}
		return rows;
	}
}

TranslatedEvent translatedSource(SdkEvent event)
{
	import ae.utils.time.types : AbsTime;
	auto timestamp = event.timestamp.length ? parseIso8601Timestamp(event.timestamp) : AbsTime.init;
	return TranslatedEvent(null, toJson(event), timestamp);
}

TranslatedEvent withEvent(T)(TranslatedEvent source, T event)
{
	source.translated = toJson(event);
	return source;
}

@JSONPartial struct CpWarning
{
	string message;
	string warningType;
	string originatingMessageId;
}

TranslatedEvent sessionWarning(SdkEvent event, TranslatedEvent source)
{
	const warning = jsonParse!CpWarning(event.data.toJson());
	return withEvent(source, AgentNoticeEvent(uuid: event.id,
		severity: TaskDiagnosticSeverity.warning,
		subject: "Copilot warning (" ~ warning.warningType ~ ")", body: markdownLiteral(warning.message)));
}

private string sessionErrorMessage(SdkEvent event)
{
	@JSONPartial static struct Error { string message; }
	return jsonParse!Error(event.data.toJson()).message;
}

TranslatedEvent sessionError(SdkEvent event)
{
	return withEvent(translatedSource(event), ProcessStderrEvent(text: "Copilot error: "
		~ sessionErrorMessage(event)));
}

TranslatedEvent contextUsagePush(SdkEvent event)
{
	@JSONPartial static struct Usage { int currentTokens; int tokenLimit; }
	const usage = event.data.deserializeTo!Usage();
	SessionContextUsageEvent measurement;
	if (usage.currentTokens > 0)
		measurement.used_tokens = usage.currentTokens;
	if (usage.tokenLimit > 0)
		measurement.context_window = usage.tokenLimit;
	return withEvent(translatedSource(event), measurement);
}

enum copilotMcpServersLoaded = "session.mcp_servers_loaded";
enum copilotMcpServerStatusChanged = "session.mcp_server_status_changed";
enum copilotMcpServerRemoved = "session.mcp_server_removed";

bool isCopilotMcpStatusEvent(const SdkEvent event)
{
	return event.type == copilotMcpServersLoaded || event.type == copilotMcpServerStatusChanged
		|| event.type == copilotMcpServerRemoved;
}

TranslatedEvent[] ignored(SdkEvent event)
{
	switch (event.type)
	{
		case "tool.execution_progress":
			@JSONPartial static struct Progress { string toolCallId; string progressMessage; }
			auto progress = jsonParse!Progress(event.data.toJson());
			assert(progress.toolCallId.length, "Copilot tool progress has no tool-call ID");
			return null;
		case "abort":
		case "session.resume":
		case "session.tool_baseline":
		case "session.usage_record":
		case "session.request_body_compression_disabled":
		case "session.shutdown":
		case "commands.changed":
		case "pending_messages.modified":
		case "session.title_changed":
		case "session.tools_updated":
		case "session.compaction_summarized":
		case "assistant.streaming_delta":
		case "assistant.usage":
		case "permission.requested":
		case "permission.completed":
		case "session.managed_settings_resolved":
		case "session.skills_loaded":
		case copilotMcpServersLoaded:
		case "session.mcp_server_tools_loaded":
		case copilotMcpServerStatusChanged:
		case copilotMcpServerRemoved:
		case "session.custom_agents_updated":
		case "instruction.update":
		case "system.message":
		case "model.call_start":
		case "model.call_failure":
		case "model.model_call_started":
		case "model.call_finished":
		case "model.call_final_result":
		case "assistant.message_start":
		case "assistant.tool_call_delta":
		case "assistant.idle":
		case "session.idle":
		case "session.snapshot_rewind":
		case "session.usage_checkpoint":
		case "session.indexed_search":
		case "prompt_cache_prefix_change":
		case "session.info":
		case "agent.interrupted":
		case "subagent.configured":
		case "subagent.selected":
		case "session.background_tasks_changed":
			return null;
		default:
			auto row = translatedSource(event);
			row.translated = makeUnrecognizedEvent("unknown copilot event: " ~ event.type);
			return [row];
	}
}

string extractResultText(JSONFragment frag)
{
	if (frag.json.length == 0)
		return "";
	// Try as plain string first.
	try return jsonParse!string(frag.json);
	catch (Exception) {}
	// Try as object with content/detailedContent fields.
	@JSONPartial static struct ResultObj { string content; string detailedContent; }
	try
	{
		auto obj = jsonParse!ResultObj(frag.json);
		if (obj.content.length > 0)
			return obj.content;
		if (obj.detailedContent.length > 0)
			return obj.detailedContent;
	}
	catch (Exception) {}
	return "";
}

private JSONFragment extractStructuredToolResult(JSONFragment result)
{
	@JSONPartial static struct Result { @JSONOptional JSONFragment structuredContent; }
	try return jsonParse!Result(result.json).structuredContent;
	catch (Exception) return JSONFragment.init;
}


enum SubmissionPhase { queued, dispatched, replied, echoed, terminal }
enum ReceiptEffect { none, accept, reject }

final class Submission
{
	string text;
	CopilotAttachment[] attachments;
	string correlationId;
	bool isContextBootstrap;
	Promise!AgentSubmissionReceipt promise;
	SubmissionPhase phase;
	string messageId;
	SessionOutput.Barrier echoBarrier;
	bool cancelled;

	this(string text, string correlationId,
		bool isContextBootstrap)
	{
		this.text = text;
		this.correlationId = correlationId;
		this.isContextBootstrap = isContextBootstrap;
		this.promise = new Promise!AgentSubmissionReceipt;
		this.echoBarrier = new SessionOutput.Barrier;
	}
}

enum CorrectionPhase { pending, importing }
enum CorrectionReply { none, ok }

final class Correction
{
	string content;
	Promise!void result;
	CorrectionPhase phase;
	CorrectionReply reply;
	string echoNativeId;
	TranslatedEvent[] echoRows;
	bool cancelled;

	this(string content)
	{
		this.content = content;
		result = new Promise!void;
	}
}

unittest // A completed child fold does not retain later owner events.
{
	import std.algorithm : find;
	import cydo.agent.drivers.copilot_reasoning_test : copilotCapture;

	auto journal = copilotCapture!"nest/owner"();
	auto start = journal.find!(event => event.type == "subagent.started");
	const child = start[0].agentId;
	auto terminal = start.find!(event => event.type == "subagent.completed" && event.agentId == child);
	auto core = CopilotHistoryCore(new CopilotAgentScopes, child);
	foreach (event; journal[0 .. $ - terminal.length + 1])
		core.feed(event, true);
	assert(!core.runOpen);

	size_t ownerEvents;
	foreach (event; terminal[1 .. $])
	{
		core.feed(event, true);
		if (isCopilotRootEvent(event))
			++ownerEvents;
		assert(!core.chain.links.length && !core.chain.awaited.length, event.type);
	}
	assert(ownerEvents);
}

struct CopilotSendLedger
{
	private Vec!Submission queued_;
	private Submission[] written;
	private bool[string] unrepresentedRoots;
	private Correction correction_;

	version (unittest) size_t queuedCount() const { return queued_.length; }
	version (unittest) size_t awaitingEchoCount() const { return written.length; }
	Correction correction() { return correction_; }

	bool settled() const
	{
		return !queued_.length && !unresolvedDispatch && !unrepresentedRoots.length && !correction_;
	}

	bool unresolvedDispatch() const { return written.length != 0; }

	bool hasDispatched() const
	{
		return written.any!(entry => entry.phase == SubmissionPhase.dispatched);
	}

	bool awaitingReply(string messageId) const
	{
		assert(messageId.length);
		return hasDispatched && !written.any!(entry => entry.messageId == messageId);
	}

	bool mayDispatch(bool alive, bool ready, bool closing, bool runOpen) const
	{
		return canDispatch(alive, ready, closing, runOpen) && queued_.length;
	}

	bool mayDispatchNew(bool alive, bool ready, bool closing, bool runOpen) const
	{
		return canDispatch(alive, ready, closing, runOpen) && !queued_.length;
	}

	private bool canDispatch(bool alive, bool ready, bool closing, bool runOpen) const
	{
		return alive && ready && !closing && !runOpen && !unresolvedDispatch && !correction_;
	}

	bool mayImport(bool alive, bool ready, bool closing, bool runOpen) const
	{
		return alive && ready && !closing && !runOpen && !unresolvedDispatch
			&& correction_ && correction_.phase == CorrectionPhase.pending;
	}

	void enqueue(Submission submission)
	{
		assert(submission.phase == SubmissionPhase.queued);
		queued_ ~= submission;
	}

	Submission dispatchHead()
	{
		assert(queued_.length && !unresolvedDispatch && !correction_);
		auto submission = queued_.front;
		queued_.popFront();
		submission.phase = SubmissionPhase.dispatched;
		written ~= submission;
		return submission;
	}

	void reply(Submission submission, string messageId)
	{
		assert(submission.phase == SubmissionPhase.dispatched && messageId.length && !findReplied(messageId));
		submission.phase = SubmissionPhase.replied;
		submission.messageId = messageId;
	}

	ReceiptEffect replyFailed(Submission submission)
	{
		assert(submission.phase == SubmissionPhase.dispatched);
		return terminal(submission);
	}

	Submission findReplied(string messageId)
	{
		assert(messageId.length);
		foreach (submission; written)
			if (submission.phase == SubmissionPhase.replied && submission.messageId == messageId)
				return submission;
		return null;
	}

	ReceiptEffect echo(Submission submission, string nativeId)
	{
		assert(submission && submission.phase == SubmissionPhase.replied);
		removeWritten(submission);
		submission.phase = SubmissionPhase.echoed;
		if (submission.cancelled)
		{
			unrepresentedRoots[nativeId] = true;
			return ReceiptEffect.none;
		}
		return ReceiptEffect.accept;
	}

	ReceiptEffect terminal(Submission submission)
	{
		removeWritten(submission);
		submission.phase = SubmissionPhase.terminal;
		if (submission.cancelled)
			return ReceiptEffect.none;
		return ReceiptEffect.reject;
	}

	private void removeWritten(Submission submission)
	{
		foreach (i, candidate; written)
			if (candidate is submission)
			{
				written = written[0 .. i] ~ written[i + 1 .. $];
				return;
			}
		assert(false, "Copilot submission transition has no dispatched entry");
	}

	void beginCorrection(Correction pending)
	{
		assert(!correction_ && pending.phase == CorrectionPhase.pending);
		correction_ = pending;
	}

	Correction dispatchCorrection()
	{
		assert(correction_ && correction_.phase == CorrectionPhase.pending && !unresolvedDispatch);
		correction_.phase = CorrectionPhase.importing;
		return correction_;
	}

	bool correctionEcho(string content, string nativeId, TranslatedEvent[] rows)
	{
		assert(correction_ && correction_.phase == CorrectionPhase.importing
			&& !correction_.echoNativeId.length && correction_.content == content,
			"Copilot correction echo has no matching import");
		correction_.echoNativeId = nativeId;
		correction_.echoRows = rows;
		if (correction_.cancelled)
		{
			discardCorrectionEcho();
			correction_ = null;
			return false;
		}
		return finishCorrectionIfConfirmed();
	}

	bool correctionReply(Correction pending, bool success)
	{
		assert(correction_ is pending && pending.phase == CorrectionPhase.importing
			&& pending.reply == CorrectionReply.none);
		if (!success)
		{
			discardCorrectionEcho();
			correction_ = null;
			return false;
		}
		pending.reply = CorrectionReply.ok;
		return finishCorrectionIfConfirmed();
	}

	private bool finishCorrectionIfConfirmed()
	{
		if (correction_.reply != CorrectionReply.ok || !correction_.echoNativeId.length)
			return false;
		assert(!correction_.cancelled);
		correction_ = null;
		return true;
	}

	private void discardCorrectionEcho()
	{
		if (correction_.echoNativeId.length)
			unrepresentedRoots[correction_.echoNativeId] = true;
		correction_.echoRows = null;
	}

	CpClosedWrites invalidate()
	{
		auto rejected = closeQueue();
		foreach (submission; written)
		{
			if (!submission.cancelled)
				rejected ~= submission;
			submission.cancelled = true;
		}
		Correction correction;
		if (correction_ && !correction_.cancelled)
		{
			correction = correction_;
			correction.cancelled = true;
			discardCorrectionEcho();
			if (correction.phase == CorrectionPhase.pending || correction.echoNativeId.length)
				correction_ = null;
		}
		return CpClosedWrites(move(rejected), correction);
	}

	Vec!Submission closeQueue()
	{
		auto rejected = move(queued_);
		foreach (submission; rejected[])
		{
			submission.phase = SubmissionPhase.terminal;
		}
		return rejected;
	}

	CpClosedWrites close()
	{
		auto rejected = closeQueue();
		foreach (submission; written)
		{
			submission.phase = SubmissionPhase.terminal;
			if (!submission.cancelled)
				rejected ~= submission;
		}
		written = null;
		auto correction = correction_;
		correction_ = null;
		unrepresentedRoots = null;
		return CpClosedWrites(move(rejected), correction && !correction.cancelled ? correction : null);
	}
}

struct CpClosedWrites
{
	Vec!Submission submissions;
	Correction correction;
}
