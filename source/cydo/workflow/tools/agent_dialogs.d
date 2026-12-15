module cydo.workflow.tools.agent_dialogs;

import ae.sys.timing : TimerTask, setTimeout;
import core.time : msecs;
import cydo.agent.session : AgentDialog, agentDialogNowMs, AgentDialogOutcome, ExtensionDialogSession;
import cydo.protocol : AgentDialogKind, AgentDialogMessage, AgentDialogPayload, AgentDialogResponseRequest,
	AgentDialogResult;
import std.algorithm : canFind, countUntil;

package(cydo):

final class AgentDialogs
{
	private struct Entry
	{
		AgentDialog dialog;
		ExtensionDialogSession session;
		TimerTask timer;
	}

	private Entry[][int] queues;

	bool pending(int tid) const
	{
		return (tid in queues) !is null;
	}

	void add(int tid, ExtensionDialogSession session, AgentDialog dialog)
	{
		auto queue = queues.get(tid, null);
		assert(queue.countUntil!(entry => entry.dialog.id == dialog.id) < 0);
		TimerTask timer;
		if (dialog.deadlineMs)
		{
			auto remaining = dialog.deadlineMs - agentDialogNowMs();
			timer = setTimeout(() => session.expireDialog(dialog.id),
				(remaining > 0 ? remaining : 0).msecs);
		}
		queues[tid] = queue ~ Entry(dialog, session, timer);
	}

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
		return index == 0;
	}

	AgentDialogPayload headPayload(int tid)
	{
		auto dialog = queues[tid][0].dialog;
		return AgentDialogPayload(dialog.id, dialog.kind, dialog.title, dialog.message,
			dialog.options, dialog.placeholder, dialog.deadlineMs);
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
		final switch (response.outcome)
		{
		case AgentDialogResult.value:
			if (response.value is null ||
				!(entry.dialog.kind == AgentDialogKind.input ||
					(entry.dialog.kind == AgentDialogKind.select && entry.dialog.options.canFind(response.value))))
				return;
			break;
		case AgentDialogResult.confirmed, AgentDialogResult.declined:
			if (entry.dialog.kind != AgentDialogKind.confirm || response.value !is null)
				return;
			break;
		case AgentDialogResult.cancelled:
			if (response.value !is null)
				return;
			break;
		}
		entry.session.respondDialog(response.dialog_id, AgentDialogOutcome(response.outcome, response.value));
	}
}
