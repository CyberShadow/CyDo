module cydo.workflow.tools.agent_dialogs;

import ae.sys.timing : TimerTask, setTimeout;
import core.time : Duration, msecs;
import cydo.agent.session : AgentDialog, agentDialogNowMs, AgentDialogOutcome, AgentDialogSession;
import cydo.foundation.json : JSONFragment, JsonKind, jsonView, OwnedJSONFragment, ownJson;
import cydo.protocol : AgentDialogKind, AgentDialogMessage, AgentDialogPayload, AgentDialogResponseRequest,
	AgentDialogResult;
import std.algorithm : any, canFind, countUntil;
import std.typecons : Nullable;

package(cydo):

final class AgentDialogs
{
	private struct Entry
	{
		AgentDialog dialog;
		AgentDialogSession session;
		TimerTask timer;
		/// CyDo's countdown, which starts once the dialog is visible.
		Duration timeout;
		bool dismissed;
		/// What the user has typed into a form, unset until they type.
		OwnedJSONFragment draft;
	}

	private Entry[][int] queues;
	/// Looked up on every send: a history load renumbers the events.
	private Nullable!int delegate(int tid, string dialogId) sourceSeq;

	this(Nullable!int delegate(int tid, string dialogId) sourceSeq)
	{
		this.sourceSeq = sourceSeq;
	}

	bool pending(int tid) const
	{
		return (tid in queues) !is null;
	}

	/// Whether a queued dialog still asks for attention.
	bool notifying(int tid) const
	{
		auto queue = tid in queues;
		return queue !is null && (*queue).any!(entry => !entry.dismissed);
	}

	void dismiss(int tid)
	{
		if (auto queue = tid in queues)
			foreach (ref entry; *queue)
				entry.dismissed = true;
	}

	/// `timeout` is CyDo's own countdown; a dialog whose agent set a deadline
	/// has none.
	void add(int tid, AgentDialogSession session, AgentDialog dialog, Duration timeout = Duration.zero)
	{
		auto queue = queues.get(tid, null);
		assert(queue.countUntil!(entry => entry.dialog.id == dialog.id) < 0);
		TimerTask timer;
		if (dialog.deadlineMs)
			timer = expireAt(session, dialog.id, dialog.deadlineMs);
		queues[tid] = queue ~ Entry(dialog, session, timer, timeout);
	}

	private static TimerTask expireAt(AgentDialogSession session, string id, long deadlineMs)
	{
		auto remaining = deadlineMs - agentDialogNowMs();
		return setTimeout(() => session.expireDialog(id), (remaining > 0 ? remaining : 0).msecs);
	}

	/// Start the head's countdown, if it has one still to start.
	bool startCountdown(int tid)
	{
		auto head = &queues[tid][0];
		if (head.timeout == Duration.zero)
			return false;
		head.dialog.deadlineMs = agentDialogNowMs() + head.timeout.total!"msecs";
		head.timer = expireAt(head.session, head.dialog.id, head.dialog.deadlineMs);
		head.timeout = Duration.zero;
		return true;
	}

	/// Stop the countdown CyDo runs for the head. Returns false for a stale ID.
	bool stopCountdown(int tid, string id)
	{
		auto queue = tid in queues;
		if (queue is null || (*queue)[0].dialog.id != id)
			return false;
		auto head = &(*queue)[0];
		if (head.dialog.kind != AgentDialogKind.form && head.dialog.kind != AgentDialogKind.url)
			return false;
		if (head.timer is null || !head.timer.isWaiting)
			return false;
		head.timer.cancel();
		head.dialog.deadlineMs = 0;
		return true;
	}

	/// Note why the agent refused an answer. Returns whether the head changed.
	bool reject(int tid, string id, string message)
	{
		auto queue = tid in queues;
		if (queue is null)
			return false;
		auto index = (*queue).countUntil!(entry => entry.dialog.id == id);
		if (index < 0)
			return false;
		(*queue)[index].dialog.error = message;
		return index == 0;
	}

	/// Returns the replaced draft of the head, or null for a stale ID.
	Nullable!OwnedJSONFragment replaceDraft(int tid, string id, JSONFragment draft)
	{
		auto queue = tid in queues;
		if (queue is null || (*queue)[0].dialog.id != id)
			return typeof(return).init;
		auto head = &(*queue)[0];
		auto old = head.draft.json.length ? head.draft : ownJson(JSONFragment("{}"));
		head.draft = ownJson(draft);
		return typeof(return)(old);
	}

	bool isHead(int tid, string id) const
	{
		auto queue = tid in queues;
		return queue !is null && (*queue)[0].dialog.id == id;
	}

	/// Returns whether the dialog was queued.
	bool remove(int tid, string id)
	{
		auto queue = tid in queues;
		if (queue is null)
			return false;
		auto index = (*queue).countUntil!(entry => entry.dialog.id == id);
		if (index < 0)
			return false;
		if ((*queue)[index].timer !is null && (*queue)[index].timer.isWaiting)
			(*queue)[index].timer.cancel();
		if ((*queue).length == 1)
			queues.remove(tid);
		else
			*queue = (*queue)[0 .. index] ~ (*queue)[index + 1 .. $];
		return true;
	}

	AgentDialogPayload headPayload(int tid)
	{
		auto head = queues[tid][0];
		auto dialog = head.dialog;
		return AgentDialogPayload(dialog.id, dialog.kind, dialog.title, dialog.message,
			dialog.options, dialog.placeholder, dialog.deadlineMs, dialog.server,
			dialog.fields, dialog.url, dialog.canDecline, dialog.error,
			sourceSeq(tid, dialog.id), JSONFragment(head.draft.json));
	}

	AgentDialogMessage head(int tid)
	{
		if (!pending(tid))
			return AgentDialogMessage(tid: tid, dialog_id: "", title: "");
		auto payload = headPayload(tid);
		return AgentDialogMessage("agent_dialog", tid, payload.tupleof);
	}

	void respond(AgentDialogResponseRequest response)
	{
		auto queue = response.tid in queues;
		if (queue is null || (*queue)[0].dialog.id != response.dialog_id)
			return;
		auto entry = (*queue)[0];
		if (entry.dialog.deadlineMs && agentDialogNowMs() >= entry.dialog.deadlineMs)
		{
			entry.session.expireDialog(response.dialog_id);
			return;
		}
		const kind = entry.dialog.kind;
		if (response.content.json.length && response.outcome != AgentDialogResult.submitted)
			return;
		final switch (response.outcome)
		{
		case AgentDialogResult.value:
			if (response.value is null ||
				!(kind == AgentDialogKind.input ||
					(kind == AgentDialogKind.select && entry.dialog.options.canFind(response.value))))
				return;
			break;
		case AgentDialogResult.confirmed:
			if ((kind != AgentDialogKind.confirm && kind != AgentDialogKind.url) || response.value !is null)
				return;
			break;
		case AgentDialogResult.declined:
			if ((kind != AgentDialogKind.confirm && !entry.dialog.canDecline) || response.value !is null)
				return;
			break;
		case AgentDialogResult.cancelled:
			if (response.value !is null)
				return;
			break;
		case AgentDialogResult.submitted:
			if (kind != AgentDialogKind.form || response.value !is null ||
				!isFieldObject(response.content, JsonKind.boolean, JsonKind.number, JsonKind.string))
				return;
			break;
		}
		entry.session.respondDialog(response.dialog_id,
			AgentDialogOutcome(response.outcome, response.value, ownJson(response.content)));
	}
}

/// Whether `content` is an object whose values are string arrays or scalars of
/// the given kinds.
bool isFieldObject(JSONFragment content, scope const JsonKind[] scalars...)
{
	if (!content.json.length || jsonView(content.json).type != JsonKind.object)
		return false;
	foreach (key, value; jsonView(content.json))
		if (value.type == JsonKind.array)
		{
			foreach (item; value)
				if (item.type != JsonKind.string)
					return false;
		}
		else if (!scalars.canFind(value.type))
			return false;
	return true;
}
