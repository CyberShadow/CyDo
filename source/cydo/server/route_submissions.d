module cydo.server.route_submissions;

import std.algorithm : filter;
import std.array : array;

import ae.net.http.websocket : WebSocketAdapter;
import ae.utils.promise : Promise;

import cydo.agent.session : AgentSubmissionReceipt, MessageSource, SessionSubmissionCancelled,
	submissionRejectionKind;
import cydo.domain.tasks.model : TaskData;
import cydo.protocol : BrowserSubmissionRejectionKind, ContentBlock;
import cydo.workflow.history.pipeline : HistoryEventPipeline;
import cydo.workflow.sessions.task_runner : TaskSessionRunner;

package(cydo.server) string browserSubmissionRejectionReason(Exception failure)
{
	return cast(SessionSubmissionCancelled) failure
		? "Session ended before the message was delivered" : failure.msg;
}

struct RouteSubmissionsHost
{
	TaskData* delegate(int tid) getTask;
	TaskSessionRunner delegate() taskSessionRunner;
	HistoryEventPipeline delegate() historyPipeline;
	void delegate(WebSocketAdapter ws, string nonce, int tid,
		BrowserSubmissionRejectionKind kind, string reason) sendBrowserSubmissionRejected;
	void delegate(int tid) touchAndPersistLastActive;
	void delegate(int tid) broadcastTaskUpdate;
	void delegate(ref TaskData task, string draft) clearDraftOnAcceptance;
	void delegate(ref TaskData task, const string[] ids) removeDraftImages;
	void delegate(Exception error) failFast;
}

final class RouteSubmissions
{
	private RouteSubmissionsHost host_;

	this(RouteSubmissionsHost host)
	{
		host_ = host;
	}

	void dispatch(WebSocketAdapter ws, int tid, string nonce, ulong lineage,
		ContentBlock[] blocks, string draft, const string[] draftImages)
	{
		auto runner = host_.taskSessionRunner();
		auto dispatchTask = host_.getTask(tid);
		auto lease = runner.writableResourceRoute(*dispatchTask);

		void reject(TaskData* task, Exception failure = null)
		{
			const ended = failure is null || !runner.isWritable(lease.get);
			const kind = ended ? BrowserSubmissionRejectionKind.session_ended : submissionRejectionKind(failure);
			auto reason = ended ? "Session ended before the message was delivered"
				: browserSubmissionRejectionReason(failure);
			task.releaseUiNonceLease(nonce, lineage, kind, reason);
			host_.sendBrowserSubmissionRejected(ws, nonce, tid, kind, reason);
		}

		if (lease.isNull)
			return reject(dispatchTask);
		auto route = lease.get.route;
		const(ContentBlock)[] toSend = route.supportsImages
			? blocks : blocks.filter!(block => block.type != "image").array;
		auto history = host_.historyPipeline();

		void accept(AgentSubmissionReceipt receipt)
		{
			auto task = host_.getTask(tid);
			if (task is null)
				return;
			if (!runner.isWritable(lease.get))
				return reject(task);
			history.appendUnconfirmedUserMessage(tid, blocks, null, null,
				nonce, null, nonce, receipt == AgentSubmissionReceipt.appServerAccepted, ws, false);
			task.recentNonces[nonce] = true;
			task.releaseUiNonceLease(nonce, lineage);
			host_.touchAndPersistLastActive(tid);
			host_.clearDraftOnAcceptance(*task, draft);
			if (draftImages.length)
				host_.removeDraftImages(*task, draftImages);
			host_.broadcastTaskUpdate(tid);
		}

		history.awaitRouteReceipt(tid, nonce, () => accept(AgentSubmissionReceipt.appServerAccepted));
		void rejectSubmission(Exception e)
		{
			const awaiting = history.takeRouteReceipt(tid, nonce);
			assert(awaiting, "A rejected route submission already echoed");
			if (auto task = host_.getTask(tid))
				reject(task, e);
		}

		Promise!AgentSubmissionReceipt submission;
		try
			submission = route.sendMessage(toSend, nonce, false, null, MessageSource.user);
		catch (Exception e)
		{
			rejectSubmission(e);
			return;
		}
		submission.then((AgentSubmissionReceipt receipt) {
			if (history.takeRouteReceipt(tid, nonce))
				accept(receipt);
			else
				assert(receipt == AgentSubmissionReceipt.appServerAccepted);
		}, &rejectSubmission).except(host_.failFast).ignoreResult();
	}
}
