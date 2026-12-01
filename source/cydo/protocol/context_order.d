module cydo.protocol.context_order;

import ae.utils.json : JSONOptional, JSONPartial;

import cydo.protocol : TranslatedEvent, translatedEventAs;

package(cydo):

struct ContextTarget
{
	string kind;
	string id;
}

/// Holds translated context until both destinations have been emitted.
struct ContextOrder
{
	private static struct Held
	{
		TranslatedEvent event;
		int missing;
	}

	private bool[ContextTarget] established;
	private Held[string] held;
	private string[][ContextTarget] waiting;
	private string[] ready;
	private bool[string] published;

	// A live merge verdict is admitted once. Context replay can revise
	// context owners, but cannot recreate an admitted merge.
	private TranslatedEvent[string] claudeMerges;
	private TranslatedEvent[] readyClaudeMerges;

	bool acceptClaudeMerge(string canonical, TranslatedEvent event, bool loaded)
	{
		if (ContextTarget("claude-user-echo", canonical) in established)
		{
			if (loaded)
				return true;
			readyClaudeMerges ~= event;
		}
		else
		{
			assert(canonical !in claudeMerges, "duplicate held Claude merge");
			claudeMerges[canonical] = event;
		}
		return false;
	}

	void establishClaudeUserEcho(string uuid)
	{
		establish(ContextTarget("claude-user-echo", uuid));
		if (auto merge = uuid in claudeMerges)
		{
			readyClaudeMerges ~= *merge;
			claudeMerges.remove(uuid);
		}
	}

	static ContextTarget target(string type, string itemType, string itemId, string uuid)
	{
		switch (type)
		{
			case "item/started":
				if (itemType == "tool_use")
					return ContextTarget("tool", itemId);
				if (itemType != "user_message")
					break;
				goto case "turn/stop";
			case "turn/stop", "session/compacted", "agent/notice", "agent/command_output":
				return ContextTarget("message", uuid);
			default:
				break;
		}
		return ContextTarget.init;
	}

	@JSONPartial private struct Record
	{
		string uuid;
		ContextTarget owner;
		@JSONOptional string setup_anchor;
	}

	/// True when the record can be appended now. A replay prefix is
	/// installed before any live context that arrived while it was loading.
	bool accept(TranslatedEvent event, bool loaded)
	{
		auto record = translatedEventAs!Record(event.translated);
		if (record.uuid in published)
			return false;
		assert(record.uuid !in held, "duplicate held Claude context record");
		auto anchor = ContextTarget("message", record.setup_anchor);
		bool needsOwner = record.owner !in established;
		bool needsAnchor = anchor.id.length && anchor != record.owner && anchor !in established;
		if (loaded && !needsOwner && !needsAnchor)
			return true;
		held[record.uuid] = Held(event, cast(int) needsOwner + cast(int) needsAnchor);
		if (needsOwner)
			waiting[record.owner] ~= record.uuid;
		if (needsAnchor)
			waiting[anchor] ~= record.uuid;
		if (!needsOwner && !needsAnchor)
			ready ~= record.uuid;
		return false;
	}

	void notePublished(string uuid)
	{
		published[uuid.idup] = true;
		// The installed prefix may supply a record still held by the live feed.
		held.remove(uuid);
	}

	bool isPublished(string uuid)
	{
		return (uuid in published) !is null;
	}

	void establish(ContextTarget key)
	{
		if (!key.id.length || key in established)
			return;
		established[ContextTarget(key.kind, key.id.idup)] = true;
		auto records = key in waiting;
		if (records is null)
			return;
		foreach (uuid; *records)
			if (auto record = uuid in held)
				if (--record.missing == 0)
					ready ~= uuid;
		waiting.remove(key);
	}

	TranslatedEvent[] takeReady()
	{
		TranslatedEvent[] result;
		foreach (uuid; ready)
			if (auto record = uuid in held)
			{
				result ~= record.event;
				held.remove(uuid);
			}
		ready = null;
		result ~= readyClaudeMerges;
		readyClaudeMerges = null;
		return result;
	}

	/// A revised transcript verdict may give an unpublished record a different owner.
	void clearHolds()
	{
		held = null;
		waiting = null;
		ready = null;
	}

	// Historical translators and live output use the same target identities.
	TranslatedEvent[] order(TranslatedEvent[] events)
	{
		@JSONPartial static struct Identity
		{
			string type;
			@JSONOptional string item_type, item_id, uuid;
		}
		TranslatedEvent[] ordered;
		foreach (event; events)
		{
			auto probe = translatedEventAs!Identity(event.translated);
			if (probe.type == "agent/context")
			{
				if (!accept(event, true))
					continue;
				notePublished(probe.uuid);
			}
			ordered ~= event;
			establish(target(probe.type, probe.item_type, probe.item_id, probe.uuid));
			foreach (readyEvent; takeReady())
			{
				notePublished(translatedEventAs!Identity(readyEvent.translated).uuid);
				ordered ~= readyEvent;
			}
		}
		return ordered;
	}
}
