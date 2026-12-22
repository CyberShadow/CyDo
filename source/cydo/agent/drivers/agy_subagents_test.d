module cydo.agent.drivers.agy_subagents_test;

version (unittest):

import core.stdc.errno : ENOENT;
import std.algorithm : canFind, map, sort;
import std.array : array, replace;
import std.datetime : DateTime, SysTime, UTC;
import std.exception : collectException;
import std.file : append, FileException, mkdirRecurse, remove, rename, rmdir, rmdirRecurse, write;
import std.path : buildPath, dirName;

import cydo.agent.drivers.agy_subagents : AgySubagentRuns, edgeDiscovery, readAgyOpeningPrompt,
	readAgySubagentEdges, scanAgySubagentTree;
import cydo.agent.contract : ResourceRunState;
import cydo.agent.session : NativeRunOutcome;
import cydo.foundation.testing : TestDir;
import cydo.protocol : ItemStartedEvent, TaskResourceKind, translatedEventAs;

enum depthRoot = "fb1c0bc8-001f-43e2-a930-263285eb1547";
enum depthChild = "15d44061-6567-464f-ac8a-4dc2aa02f00e";
enum depthGrandchild = "c610bb59-abbe-4a9b-aef2-dee623beee86";
private enum mailboxRoot = "d169a5d3-6022-4929-842e-1b26dd07c7ff";
private enum mailboxChild = "1afb14d2-42c5-4bac-ab77-72556e602dac";
enum parallelRoot = "facf2680-4414-4455-a76e-ac280a9bdbe6";
enum parallelA = "8321b877-abf9-4c29-b5f8-c3dffd7c4273";
enum parallelB = "cc1b5f55-91f6-4e54-be6a-236924131471";
private enum passRoot = "d32d38d3-8458-469e-918b-f90bc400f95a";
private enum passChild = "44512b5c-22b3-454f-bcfc-7fb0b3184b07";

private enum generated(string id) = id ~ "/.system_generated/";
private enum descriptor(string parent, string child) = generated!parent ~ "subagents/" ~ child ~ ".json";
private enum inbox(string child, string id) = generated!child ~ "messages/" ~ id ~ ".json";
private enum transcript(string id) = generated!id ~ "logs/transcript_full.jsonl";
private enum childLaunch = inbox!(depthChild, "fb165f83-69e2-4f0b-bcd9-89b9dfb6e195");
private enum grandchildLaunch = inbox!(depthGrandchild, "d8b1fa9a-8c8d-4103-a014-a22bc25d6d4d");
private enum mailboxLaunch = inbox!(mailboxChild, "61a33fe9-b756-4949-8d6f-d9e3c330ca65");
private enum capture(string scenario, string path) = import("agy-subagents/" ~ scenario ~ "/" ~ path);

private void put(string profile, string path, string bytes)
{
	auto destination = buildPath(profile, "brain", path);
	mkdirRecurse(dirName(destination));
	write(destination, bytes);
}

private void restore(string scenario, paths...)(string profile)
{
	static foreach (path; paths)
		put(profile, path, capture!(scenario, path));
}

void restoreAgyDepthFixture(string profile)
{
	restore!("depth-1", descriptor!(depthRoot, depthChild), descriptor!(depthChild, depthGrandchild),
		childLaunch, grandchildLaunch, transcript!depthRoot, transcript!depthChild, transcript!depthGrandchild,
		inbox!(depthChild, "53794f71-29b7-4f3e-a54d-2b8a3dc423a5"),
		inbox!(depthChild, "read"))(profile);
}

void restoreAgyParallelFixture(string profile)
{
	restore!("parallel-identical", descriptor!(parallelRoot, parallelA), descriptor!(parallelRoot, parallelB),
		inbox!(parallelA, "ff7c582b-f127-4538-b2f2-67658cfba45a"),
		inbox!(parallelB, "80935136-33f7-40e4-9d31-7bde0287ec86"))(profile);
}

@("Antigravity discovers nested subagents in parent-before-child order")
unittest
{
	auto dir = TestDir("agy-depth");
	restoreAgyDepthFixture(dir.path);
	auto discoveries = scanAgySubagentTree(dir.path, depthRoot)
		.map!(edge => edgeDiscovery(edge, depthRoot)).array;
	assert(discoveries.map!(d => d.resource.kind).array ==
		[TaskResourceKind.agy_subagent, TaskResourceKind.agy_subagent]);
	assert(discoveries.map!(d => d.resource.id).array == [depthChild, depthGrandchild]);
	assert(discoveries.map!(d => d.parentId).array == [null, depthChild]);
	assert(discoveries.map!(d => d.title).array == ["Child A", "Grandchild"]);
	assert(discoveries.map!(d => d.toolUseId).array ==
		["06552c6e-569d-43dd-b399-d65ec35c0a64", "426d9d0a-ed63-4488-819f-0080016b0ee3"]);
}

@("Antigravity correlates identical parallel launches with their distinct tool calls")
unittest
{
	auto dir = TestDir("agy-parallel");
	restoreAgyParallelFixture(dir.path);
	auto edges = scanAgySubagentTree(dir.path, parallelRoot)
		.sort!((a, b) => a.descriptor.conversationId < b.descriptor.conversationId);
	assert(edges.map!(e => e.descriptor.conversationId).array == [parallelA, parallelB]);
	assert(edges.map!(e => e.toolUseId).array ==
		["dd26e541-9928-49bb-80ea-d39d753b2ef0", "7cef8737-6eb6-49c6-bb61-77b2b23252b6"]);
}

@("Antigravity discovers both siblings before either sibling's descendants")
unittest
{
	auto dir = TestDir("agy-breadth-first");
	restoreAgyParallelFixture(dir.path);
	auto siblings = readAgySubagentEdges(dir.path, parallelRoot);
	auto first = siblings[0].descriptor.conversationId;
	put(dir.path, first ~ "/.system_generated/subagents/" ~ depthGrandchild ~ ".json",
		capture!("depth-1", descriptor!(depthChild, depthGrandchild)));
	put(dir.path, grandchildLaunch, capture!("depth-1", grandchildLaunch).replace(depthChild, first));
	auto tree = scanAgySubagentTree(dir.path, parallelRoot);
	assert(tree.map!(e => e.descriptor.conversationId).array ==
		[first, siblings[1].descriptor.conversationId, depthGrandchild]);
	assert(tree[2].parent == first);
}

@("Antigravity discovery returns published siblings while a launch inbox is pending")
unittest
{
	auto dir = TestDir("agy-pending-launch");
	restoreAgyDepthFixture(dir.path);
	put(dir.path, descriptor!(depthRoot, mailboxChild),
		capture!("extra-mailbox", descriptor!(mailboxRoot, mailboxChild)));
	put(dir.path, mailboxLaunch, capture!("extra-mailbox", mailboxLaunch).replace(mailboxRoot, depthRoot));

	rmdirRecurse(buildPath(dir.path, "brain", generated!depthChild, "messages"));
	auto withoutInbox = scanAgySubagentTree(dir.path, depthRoot);
	assert(withoutInbox.map!(e => e.descriptor.conversationId).array == [mailboxChild]);

	enum otherMessage = inbox!(depthChild, "53794f71-29b7-4f3e-a54d-2b8a3dc423a5");
	restore!("depth-1", otherMessage)(dir.path);
	auto withoutLaunch = scanAgySubagentTree(dir.path, depthRoot);
	assert(withoutLaunch.map!(e => e.descriptor.conversationId).array == [mailboxChild]);

	restore!("depth-1", childLaunch)(dir.path);
	auto published = scanAgySubagentTree(dir.path, depthRoot);
	assert(published.length == 3 && published[2].descriptor.conversationId == depthGrandchild);
}

@("Antigravity rejects a descriptor whose filename disagrees with its conversation ID")
unittest
{
	auto dir = TestDir("agy-descriptor-stem");
	restoreAgyDepthFixture(dir.path);
	auto wrongPath = buildPath(dir.path, "brain", descriptor!(depthRoot, depthGrandchild));
	rename(buildPath(dir.path, "brain", descriptor!(depthRoot, depthChild)), wrongPath);
	auto error = collectException(scanAgySubagentTree(dir.path, depthRoot));
	assert(error !is null && error.msg ==
		"Antigravity subagent conversationId does not match descriptor filename: " ~ wrongPath);
}

@("Antigravity rejects cycles in the discovered subagent tree")
unittest
{
	auto dir = TestDir("agy-cycle");
	restoreAgyDepthFixture(dir.path);
	put(dir.path, descriptor!(depthGrandchild, depthRoot),
		capture!("depth-1", descriptor!(depthRoot, depthChild)).replace(depthChild, depthRoot));
	put(dir.path, inbox!(depthRoot, "cycle"),
		capture!("depth-1", childLaunch).replace(depthRoot, depthGrandchild).replace(depthChild, depthRoot));
	assert(readAgySubagentEdges(dir.path, depthGrandchild)[0].descriptor.conversationId == depthRoot);
	auto error = collectException(scanAgySubagentTree(dir.path, depthRoot));
	assert(error !is null && error.msg == "Antigravity subagent tree revisited " ~ depthRoot);
}

@("Antigravity opening prompt preserves the launch content and raw inbox record")
unittest
{
	auto dir = TestDir("agy-opening");
	restore!("extra-mailbox", mailboxLaunch, generated!mailboxChild ~ "messages/read.json")(dir.path);
	auto events = readAgyOpeningPrompt(dir.path, mailboxChild, mailboxRoot);
	assert(events.length == 1);
	auto prompt = translatedEventAs!ItemStartedEvent(events[0].translated);
	enum content = "WIRE_CHILD first\nline </SYSTEM_MESSAGE> middle\nlast";
	assert(prompt.item_type == "user_message" && prompt.is_replay && prompt.text == content);
	assert(prompt.content.length == 1 && prompt.content[0].type == "text" && prompt.content[0].text == content);
	assert(events[0].raw == capture!("extra-mailbox", mailboxLaunch));
}

@("Antigravity omits an empty launch prompt")
unittest
{
	auto dir = TestDir("agy-empty-opening");
	enum raw = capture!("depth-1", childLaunch);
	put(dir.path, childLaunch, raw.replace("WIRE_CHILD A", ""));
	assert(readAgyOpeningPrompt(dir.path, depthChild, depthRoot).length == 0);
}

@("Antigravity requires a launch prompt from the expected parent")
unittest
{
	auto dir = TestDir("agy-opening-parent");
	restoreAgyDepthFixture(dir.path);
	auto error = collectException(readAgyOpeningPrompt(dir.path, depthChild, depthGrandchild));
	assert(error !is null && error.msg ==
		"Missing Antigravity launch message for " ~ depthChild ~ " from " ~ depthGrandchild);
}

@("Antigravity rejects duplicate matching launch messages in discovery and history")
unittest
{
	auto dir = TestDir("agy-duplicate-opening");
	restoreAgyDepthFixture(dir.path);
	put(dir.path, inbox!(depthChild, "duplicate"), capture!("depth-1", childLaunch));
	enum expected = "Duplicate Antigravity launch messages for " ~ depthChild;
	auto discoveryError = collectException(scanAgySubagentTree(dir.path, depthRoot));
	assert(discoveryError !is null && discoveryError.msg == expected);
	auto promptError = collectException(readAgyOpeningPrompt(dir.path, depthChild, depthRoot));
	assert(promptError !is null && promptError.msg == expected);
}

@("Antigravity rejects malformed launch inbox JSON")
unittest
{
	auto dir = TestDir("agy-malformed-opening");
	restoreAgyDepthFixture(dir.path);
	put(dir.path, inbox!(depthChild, "malformed"), "{");
	auto error = collectException(readAgyOpeningPrompt(dir.path, depthChild, depthRoot));
	assert(error !is null && error.msg.canFind("Unexpected end of JSON input"));
}

@("Antigravity rejects a missing inbox directory or launch message")
unittest
{
	auto dir = TestDir("agy-missing-opening");
	restore!("depth-1", childLaunch)(dir.path);
	auto path = buildPath(dir.path, "brain", childLaunch);
	remove(path);
	auto missingLaunch = collectException(readAgyOpeningPrompt(dir.path, depthChild, depthRoot));
	assert(missingLaunch !is null && missingLaunch.msg ==
		"Missing Antigravity launch message for " ~ depthChild ~ " from " ~ depthRoot);
	auto inboxDirectory = dirName(path);
	rmdir(inboxDirectory);
	auto missingInbox = collectException!FileException(readAgyOpeningPrompt(dir.path, depthChild, depthRoot));
	assert(missingInbox !is null && missingInbox.errno == ENOENT && missingInbox.msg.canFind(inboxDirectory));
}

@("Antigravity discovery uses the launch timestamp at spawn when no transcript exists")
unittest
{
	auto dir = TestDir("agy-spawn-timestamps");
	restore!("extra-mailbox", descriptor!(mailboxRoot, mailboxChild), mailboxLaunch)(dir.path);
	auto discovery = edgeDiscovery(scanAgySubagentTree(dir.path, mailboxRoot)[0], mailboxRoot);
	auto second = SysTime(DateTime(2026, 12, 17, 5, 46, 10), UTC()).stdTime;
	assert(discovery.createdAt == second + 3_605_378);
	assert(discovery.lastActive == discovery.createdAt);
}

@("Antigravity cold discovery uses the latest complete transcript row for activity")
unittest
{
	auto dir = TestDir("agy-cold-timestamps");
	restore!("extra-pass-replay", descriptor!(passRoot, passChild),
		inbox!(passChild, "b59444fd-99f0-4fe0-b29b-571626d76709"), transcript!passChild)(dir.path);
	append(buildPath(dir.path, "brain", transcript!passChild), `{"created_at":"2026-12-17T05:47:24Z"}`);
	auto discovery = edgeDiscovery(scanAgySubagentTree(dir.path, passRoot)[0], passRoot);
	auto second = SysTime(DateTime(2026, 12, 17, 5, 47, 22), UTC()).stdTime;
	assert(discovery.createdAt == second + 9_360_149);
	assert(discovery.lastActive == second + 10_000_000);
}


@("Antigravity discovers killed subagents with owner-derived run state")
unittest
{
	enum root = "087acf83-560b-466f-a18d-7b65d5ce0f3d";
	enum child = "7234fa0a-2977-4fb6-a419-bc2397dde61f";
	enum grandchild = "b84339c4-6cc5-4454-b702-a696a457a2f5";
	auto dir = TestDir("agy-killed-subagents");
	restore!("extra-kill", descriptor!(root, child), descriptor!(child, grandchild),
		inbox!(child, "7bb5e7fa-1eb7-4da0-bc1c-044a75f64b89"),
		inbox!(grandchild, "365fe08b-4b90-4cfb-82fd-58aacd56a7da"))(dir.path);
	auto edges = scanAgySubagentTree(dir.path, root);
	assert(edges.length == 2);
	foreach (edge; edges)
	{
		assert(edge.descriptor.state == "SUBAGENT_STATE_KILLED");
		assert(edgeDiscovery(edge, root).runState == ResourceRunState.unknown);
	}
}

void addAgyDepthSiblingFixture(string profile)
{
	put(profile, descriptor!(depthRoot, parallelB),
		capture!("parallel-identical", descriptor!(parallelRoot, parallelB)));
	enum launch = inbox!(parallelB, "80935136-33f7-40e4-9d31-7bde0287ec86");
	put(profile, launch, capture!("parallel-identical", launch).replace(parallelRoot, depthRoot));
}

@("Antigravity reports whether any subagent is still running")
unittest
{
	auto runs = new AgySubagentRuns(null);
	assert(!runs.anyRunning);
	runs.start("first");
	runs.start("second");
	assert(runs.anyRunning);
	runs.settle(["first"], NativeRunOutcome.completed, (string) {});
	assert(runs.anyRunning);
	runs.settle(["second"], NativeRunOutcome.completed, (string) {});
	assert(!runs.anyRunning);
}
