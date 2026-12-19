module cydo.server.route_submissions;

import ae.net.http.websocket : WebSocketAdapter;
import ae.utils.promise : Promise;

import cydo.agent.session : AgentSubmissionReceipt, MessageSource, SessionSubmissionCancelled, SubmissionOutcome,
	refuseUnacceptedImages, submissionRejectionKind;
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
		dispatch(tid, nonce, blocks, ws, (SubmissionOutcome outcome) {
			auto task = host_.getTask(tid);
			if (task is null)
				return;
			if (auto failure = outcome.rejection)
			{
				auto kind = submissionRejectionKind(failure);
				auto reason = browserSubmissionRejectionReason(failure);
				task.releaseUiNonceLease(nonce, lineage, kind, reason);
				host_.sendBrowserSubmissionRejected(ws, nonce, tid, kind, reason);
				return;
			}
			task.recentNonces[nonce] = true;
			task.releaseUiNonceLease(nonce, lineage);
			host_.clearDraftOnAcceptance(*task, draft);
			if (draftImages.length)
				host_.removeDraftImages(*task, draftImages);
			host_.broadcastTaskUpdate(tid);
		});
	}

	Promise!SubmissionOutcome submit(int tid, string nonce, ContentBlock[] blocks)
	{
		auto result = new Promise!SubmissionOutcome;
		dispatch(tid, nonce, blocks, null, (SubmissionOutcome outcome) {
			if (outcome.rejection is null)
				host_.broadcastTaskUpdate(tid);
			result.fulfill(outcome);
		});
		return result;
	}

	private void dispatch(int tid, string nonce, ContentBlock[] blocks, WebSocketAdapter origin,
		void delegate(SubmissionOutcome) settle)
	{
		auto runner = host_.taskSessionRunner();
		auto lease = runner.writableResourceRoute(*host_.getTask(tid));
		if (lease.isNull)
			return settle(SubmissionOutcome(new SessionSubmissionCancelled("Session ended before the message was delivered")));
		auto route = lease.get.route;
		if (auto refusal = refuseUnacceptedImages(blocks, route))
			return settle(SubmissionOutcome(refusal));
		auto history = host_.historyPipeline();

		void accept(AgentSubmissionReceipt receipt)
		{
			if (host_.getTask(tid) is null || !runner.isWritable(lease.get))
			{
				settle(SubmissionOutcome(new SessionSubmissionCancelled("Session ended before the message was delivered")));
				return;
			}
			history.appendUnconfirmedUserMessage(tid, blocks, null, null,
				nonce, null, nonce, receipt == AgentSubmissionReceipt.appServerAccepted, origin, false);
			host_.touchAndPersistLastActive(tid);
			settle(SubmissionOutcome());
		}

		history.awaitRouteReceipt(tid, nonce, () => accept(AgentSubmissionReceipt.appServerAccepted));
		void rejectSubmission(Exception e)
		{
			const awaiting = history.takeRouteReceipt(tid, nonce);
			assert(awaiting, "A rejected route submission already echoed");
			if (host_.getTask(tid) !is null && !runner.isWritable(lease.get))
				e = new SessionSubmissionCancelled("Session ended before the message was delivered");
			settle(SubmissionOutcome(e));
		}

		Promise!AgentSubmissionReceipt submission;
		try
			submission = route.sendMessage(blocks, nonce, false, null, MessageSource.user);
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
