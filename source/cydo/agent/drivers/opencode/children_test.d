module cydo.agent.drivers.opencode.children_test;

version (unittest):

import ae.utils.promise : Promise;

import cydo.agent.drivers.opencode.children : OpencodeRunHost;
import cydo.agent.session : NativeRunOutcome, NativeRunView;

@("Closing an OpenCode run host reports host loss to an active child watch")
unittest
{
	auto host = new OpencodeRunHost((string) => Promise!void.init);
	NativeRunView[] seen;
	auto watch = host.watch("child", (view) { seen ~= view; });
	host.update("child", NativeRunView(running: true), () {});
	host.hostGone();
	assert(seen == [
		NativeRunView.init,
		NativeRunView(running: true),
		NativeRunView(outcome: NativeRunOutcome.failed, hostGone: true),
	]);
	watch.cancel();
}

@("OpenCode compaction start and completion report one history record")
unittest
{
	import cydo.agent.drivers.opencode.children : childRecordId;
	import cydo.agent.drivers.opencode.session : EventScopeEnvelope;
	import cydo.foundation.json : JSONFragment;

	string compactionId;
	assert(childRecordId(EventScopeEnvelope("evt_start", "session.compaction.started",
		JSONFragment(`{"inputID":"msg_input"}`)), compactionId) == "msg_input");
	assert(childRecordId(EventScopeEnvelope("evt_finished", "session.compaction.ended",
		JSONFragment(`{}`)), compactionId) == "msg_input");
	assert(!compactionId.length);
	assert(childRecordId(EventScopeEnvelope("evt_failed", "session.compaction.failed",
		JSONFragment(`{}`)), compactionId) == "msg_failed");
}
