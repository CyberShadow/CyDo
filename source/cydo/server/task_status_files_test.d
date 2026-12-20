module cydo.server.task_status_files_test;

version (unittest):
version (linux):

import core.time : MonoTime, msecs, seconds;
import std.algorithm : canFind;
import std.array : replicate;
import std.file : mkdir, remove, rename, rmdirRecurse, write;
import std.path : buildPath;
import std.typecons : Nullable;

import ae.net.asockets : socketManager;
import ae.sys.timing : setTimeout;
import cydo.foundation.json : jsonParse;
import cydo.foundation.testing : TestDir;
import cydo.foundation.testing.websocket : TestWebSocket;
import cydo.protocol : HistoryOperations, TaskStatusFile, TaskStatusFileMessage;
import cydo.server.task_status_files : TaskStatusFiles, TaskStatusFilesHost;
import cydo.web.client_hub : ClientHub, addTestClient;

/// Wait for the real kernel event batch before inspecting the resulting frames.
package(cydo.server) void afterStatusFileEvents(TaskStatusFiles service, void delegate() check)
{
	const deadline = MonoTime.currTime() + 60.seconds;
	void settle()
	{
		if (!service.hasWatcher() || service.pendingBytes() == 0)
			check();
		else
		{
			assert(MonoTime.currTime() < deadline, "STATUS.md watch events did not drain");
			setTimeout(&settle, 1.msecs);
		}
	}
	setTimeout(&settle, 0.msecs);
}

private final class Fixture
{
	enum tid = 1;
	enum sharedTid = 2;
	enum virtualTid = 3;

	ClientHub hub;
	TestWebSocket socket, observer;
	TaskStatusFiles service;
	string dir, path, sharedPath;

	this(string root)
	{
		dir = buildPath(root, "task");
		path = sharedPath = buildPath(dir, "STATUS.md");
		hub = new ClientHub;
		socket = new TestWebSocket;
		observer = new TestWebSocket;
		addTestClient(hub, socket);
		addTestClient(hub, observer);
		service = new TaskStatusFiles(TaskStatusFilesHost(
			clientHub: hub,
			statusFilePath: (int id) => id == virtualTid ? null : id == sharedTid ? sharedPath : path,
		));
		hub.onSubscriptionStarted = &service.subscriptionStarted;
		hub.onSubscriptionsEnded = &service.subscriptionsEnded;
	}

	void subscribe(int id = tid)
	{
		hub.subscribe(socket.client, id, Nullable!HistoryOperations.init, 1);
	}

	void close()
	{
		hub.disconnectAll();
	}

	/// Drive one or more watch steps, closing the final subscription to end the loop.
	void run(void delegate() check)
	{
		bool completed;
		afterStatusFileEvents(service, {
			check();
			close();
			completed = true;
		});
		socketManager.loop();
		assert(completed);
	}

	Nullable!TaskStatusFile takeUpdate(int id = tid)
	{
		assert(socket.sent.length == 1, "Expected exactly one STATUS.md update");
		auto msg = jsonParse!TaskStatusFileMessage(socket.sent[0]);
		assert(msg.type == "task_status_file" && msg.tid == id);
		if (!msg.status_file.isNull)
			assert(msg.status_file.get.path == path);
		socket.sent = null;
		return msg.status_file;
	}
}

@("STATUS.md snapshots read the file on demand")
unittest
{
	auto scratch = TestDir("status-file");
	auto f = new Fixture(scratch.path);
	scope (exit) f.close();
	mkdir(f.dir);
	assert(f.service.snapshot(f.tid).isNull);
	write(f.path, "# Current status");
	assert(f.service.snapshot(f.tid).get.text.get == "# Current status");
}

@("A newly created empty STATUS.md is a string on the wire")
unittest
{
	import std.json : JSONType, parseJSON;

	auto scratch = TestDir("status-file");
	auto f = new Fixture(scratch.path);
	scope (exit) f.close();
	mkdir(f.dir);
	assert(f.service.snapshot(f.tid).isNull);
	f.subscribe();

	write(f.path, "");
	f.run({
		assert(f.socket.sent.length == 1);
		auto status = parseJSON(f.socket.sent[0])["status_file"];
		assert(status["path"].str == f.path);
		assert(status["text"].type == JSONType.string && status["text"].str == "");
		assert(status["problem"].isNull);
	});
}

@("Creating STATUS.md waits for close-write to publish its text")
unittest
{
	import std.stdio : File;

	auto scratch = TestDir("status-file");
	auto f = new Fixture(scratch.path);
	scope (exit) f.close();
	mkdir(f.dir);
	f.subscribe();

	auto file = File(f.path, "w");
	file.write("partial");
	file.flush();
	bool completed;
	afterStatusFileEvents(f.service, {
		assert(f.socket.sent.length == 0);
		file.write(" and complete");
		file.close();
		afterStatusFileEvents(f.service, {
			assert(f.takeUpdate().get.text.get == "partial and complete");
			f.close();
			completed = true;
		});
	});
	socketManager.loop();
	assert(completed);
}

@("Creating a directory named STATUS.md sends a problem")
unittest
{
	auto scratch = TestDir("status-file");
	auto f = new Fixture(scratch.path);
	scope (exit) f.close();
	mkdir(f.dir);
	f.subscribe();

	mkdir(f.path);
	f.run({
		auto status = f.takeUpdate().get;
		assert(status.text.isNull && status.problem.get == "is not a regular file");
	});
}

@("Creating STATUS.md as a symlink sends a problem")
unittest
{
	import cydo.foundation.platform.fs : symlink;

	auto scratch = TestDir("status-file");
	auto f = new Fixture(scratch.path);
	scope (exit) f.close();
	mkdir(f.dir);
	auto target = buildPath(scratch.path, "existing");
	write(target, "linked status");
	f.subscribe();

	symlink(target, f.path);
	f.run({
		auto status = f.takeUpdate().get;
		assert(status.text.isNull && status.problem.get == "is a symbolic link");
	});
}

@("Creating a FIFO named STATUS.md sends a problem")
unittest
{
	import core.sys.posix.sys.stat : mkfifo;
	import std.conv : octal;
	import std.string : toStringz;

	auto scratch = TestDir("status-file");
	auto f = new Fixture(scratch.path);
	scope (exit) f.close();
	mkdir(f.dir);
	f.subscribe();

	assert(mkfifo(f.path.toStringz, octal!600) == 0);
	f.run({
		auto status = f.takeUpdate().get;
		assert(status.text.isNull && status.problem.get == "is not a regular file");
	});
}

@("Creating STATUS.md as a hard link is visible on the next snapshot")
unittest
{
	import core.sys.posix.unistd : link;
	import std.string : toStringz;

	auto scratch = TestDir("status-file");
	auto f = new Fixture(scratch.path);
	scope (exit) f.close();
	mkdir(f.dir);
	auto target = buildPath(scratch.path, "existing");
	write(target, "linked status");
	f.subscribe();

	assert(link(target.toStringz, f.path.toStringz) == 0);
	f.run({
		assert(f.socket.sent.length == 0);
		assert(f.service.snapshot(f.tid).get.text.get == "linked status");
	});
}

@("A newer open STATUS.md writer supersedes earlier events in the batch")
unittest
{
	import core.sys.posix.sys.stat : mkfifo;
	import std.conv : octal;
	import std.stdio : File;
	import std.string : toStringz;

	enum Change { unlink, renameAway, closedThenRename, truncate, append, fifoThenCreate }
	foreach (change; [Change.unlink, Change.renameAway, Change.closedThenRename,
		Change.truncate, Change.append, Change.fifoThenCreate])
	{
		auto scratch = TestDir("status-file");
		auto f = new Fixture(scratch.path);
		scope (exit) f.close();
		mkdir(f.dir);
		write(f.path, "old");
		assert(f.service.snapshot(f.tid).get.text.get == "old");
		f.subscribe();

		auto backup = buildPath(f.dir, "previous");
		final switch (change)
		{
		case Change.unlink:
			remove(f.path);
			break;
		case Change.renameAway:
			rename(f.path, backup);
			break;
		case Change.closedThenRename:
			write(f.path, "v1");
			rename(f.path, backup);
			break;
		case Change.truncate:
			write(f.path, "v1");
			break;
		case Change.append:
			break;
		case Change.fifoThenCreate:
			remove(f.path);
			assert(mkfifo(f.path.toStringz, octal!600) == 0);
			remove(f.path);
			break;
		}

		auto file = File(f.path, change == Change.append ? "a" : "w");
		file.write("partial");
		file.flush();
		bool completed;
		afterStatusFileEvents(f.service, {
			if (change == Change.truncate || change == Change.append)
				assert(f.socket.sent.length == 0);
			else
				assert(f.takeUpdate().isNull);
			file.write(" and complete");
			file.close();
			afterStatusFileEvents(f.service, {
				assert(f.takeUpdate().get.text.get
					== (change == Change.append ? "oldpartial and complete" : "partial and complete"));
				f.close();
				completed = true;
			});
		});
		socketManager.loop();
		assert(completed);
	}
}

@("Replacing STATUS.md with a directory in one batch sends a problem")
unittest
{
	auto scratch = TestDir("status-file");
	auto f = new Fixture(scratch.path);
	scope (exit) f.close();
	mkdir(f.dir);
	write(f.path, "old");
	f.service.snapshot(f.tid);
	f.subscribe();

	remove(f.path);
	mkdir(f.path);
	f.run({
		auto status = f.takeUpdate().get;
		assert(status.text.isNull && status.problem.get == "is not a regular file");
	});
}

@("Creating and closing STATUS.md in one batch publishes the complete text")
unittest
{
	auto scratch = TestDir("status-file");
	auto f = new Fixture(scratch.path);
	scope (exit) f.close();
	mkdir(f.dir);
	f.subscribe();

	write(f.path, "complete");
	f.run({ assert(f.takeUpdate().get.text.get == "complete"); });
}

@("Deleting STATUS.md in the same batch as a closed write publishes absence")
unittest
{
	auto scratch = TestDir("status-file");
	auto f = new Fixture(scratch.path);
	scope (exit) f.close();
	mkdir(f.dir);
	write(f.path, "old");
	f.service.snapshot(f.tid);
	f.subscribe();

	write(f.path, "v1");
	remove(f.path);
	f.run({ assert(f.takeUpdate().isNull); });
}

@("An in-place STATUS.md rewrite sends one update only to the subscriber")
unittest
{
	auto scratch = TestDir("status-file");
	auto f = new Fixture(scratch.path);
	scope (exit) f.close();
	mkdir(f.dir);
	write(f.path, "old");
	assert(f.service.snapshot(f.tid).get.text.get == "old");
	f.subscribe();
	assert(f.service.watchCount() == 1);

	write(f.path, "new");
	f.run({
		assert(f.takeUpdate().get.text.get == "new");
		assert(f.observer.sent.length == 0);
	});
}

@("An atomic replacement of STATUS.md sends the new text")
unittest
{
	auto scratch = TestDir("status-file");
	auto f = new Fixture(scratch.path);
	scope (exit) f.close();
	mkdir(f.dir);
	write(f.path, "old");
	f.service.snapshot(f.tid);
	f.subscribe();

	auto temporary = buildPath(f.dir, "status.tmp");
	write(temporary, "replacement");
	rename(temporary, f.path);
	f.run({ assert(f.takeUpdate().get.text.get == "replacement"); });
}

@("Deleting STATUS.md clears the subscriber's status file")
unittest
{
	auto scratch = TestDir("status-file");
	auto f = new Fixture(scratch.path);
	scope (exit) f.close();
	mkdir(f.dir);
	write(f.path, "old");
	f.service.snapshot(f.tid);
	f.subscribe();

	remove(f.path);
	f.run({ assert(f.takeUpdate().isNull); });
}

@("Rewriting identical STATUS.md text sends no update")
unittest
{
	auto scratch = TestDir("status-file");
	auto f = new Fixture(scratch.path);
	scope (exit) f.close();
	mkdir(f.dir);
	write(f.path, "same");
	f.service.snapshot(f.tid);
	f.subscribe();

	write(f.path, "same");
	assert(f.service.pendingBytes() > 0);
	f.run({ assert(f.socket.sent.length == 0); });
}

@("Invalid UTF-8 and oversized STATUS.md files send a problem")
unittest
{
	foreach (example; [["\xff", "not valid UTF-8"], ["x".replicate(64 * 1024 + 1), "is 65 KiB, over the 64 KiB limit"]])
	{
		auto scratch = TestDir("status-file");
		auto f = new Fixture(scratch.path);
		scope (exit) f.close();
		mkdir(f.dir);
		assert(f.service.snapshot(f.tid).isNull);
		f.subscribe();

		write(f.path, example[0]);
		f.run({
			auto status = f.takeUpdate().get;
			assert(status.text.isNull && status.problem.get.canFind(example[1]));
		});
	}
}

@("Subscription catches an intervening write after the history snapshot")
unittest
{
	auto scratch = TestDir("status-file");
	auto f = new Fixture(scratch.path);
	scope (exit) f.close();
	mkdir(f.dir);
	write(f.path, "snapshot");
	assert(f.service.snapshot(f.tid).get.text.get == "snapshot");

	write(f.path, "written before watch");
	f.subscribe();
	assert(f.takeUpdate().get.text.get == "written before watch");
}

@("Subscription clears the snapshot if the task directory disappeared")
unittest
{
	auto scratch = TestDir("status-file");
	auto f = new Fixture(scratch.path);
	scope (exit) f.close();
	mkdir(f.dir);
	write(f.path, "snapshot");
	assert(f.service.snapshot(f.tid).get.text.get == "snapshot");

	rmdirRecurse(f.dir);
	f.subscribe();
	assert(f.takeUpdate().isNull);
	assert(f.service.watchCount() == 0);
}

@("A fresh snapshot synchronizes subscribers before a queued change reverts")
unittest
{
	auto scratch = TestDir("status-file");
	auto f = new Fixture(scratch.path);
	scope (exit) f.close();
	mkdir(f.dir);
	write(f.path, "snapshot");
	f.service.snapshot(f.tid);
	f.subscribe();

	write(f.path, "pending update");
	assert(f.service.snapshot(f.tid).get.text.get == "pending update");
	assert(f.takeUpdate().get.text.get == "pending update");
	f.hub.subscribe(f.observer.client, f.tid, Nullable!HistoryOperations.init, 1);

	write(f.path, "snapshot");
	f.run({
		assert(f.takeUpdate().get.text.get == "snapshot");
		assert(f.observer.sent.length == 1);
		auto update = jsonParse!TaskStatusFileMessage(f.observer.sent[0]);
		assert(update.type == "task_status_file" && update.tid == f.tid);
		assert(update.status_file.get.text.get == "snapshot");
	});
}

@("A subscribed task starts watching when its missing directory is created")
unittest
{
	auto scratch = TestDir("status-file");
	auto f = new Fixture(scratch.path);
	scope (exit) f.close();
	assert(f.service.snapshot(f.tid).isNull);
	f.subscribe();
	assert(f.service.watchCount() == 0 && f.socket.sent.length == 0);

	mkdir(f.dir);
	f.service.taskDirMayExist();
	assert(f.service.watchCount() == 1);
	write(f.path, "created later");
	f.run({ assert(f.takeUpdate().get.text.get == "created later"); });
}

@("A single directory notification attaches both waiting subscribers")
unittest
{
	auto scratch = TestDir("status-file");
	auto f = new Fixture(scratch.path);
	scope (exit) f.close();
	f.subscribe();
	f.hub.subscribe(f.observer.client, f.sharedTid, Nullable!HistoryOperations.init, 1);
	assert(f.service.watchCount() == 0);

	mkdir(f.dir);
	f.service.taskDirMayExist();
	assert(f.service.watchCount() == 1);
	write(f.path, "shared directory appeared");
	f.run({
		assert(f.takeUpdate().get.text.get == "shared directory appeared");
		assert(f.observer.sent.length == 1);
		auto update = jsonParse!TaskStatusFileMessage(f.observer.sent[0]);
		assert(update.type == "task_status_file" && update.tid == f.sharedTid);
		assert(update.status_file.get.text.get == "shared directory appeared");
	});
}

@("Directory creation attaches waiting subscribers with different spellings of the same path")
unittest
{
	auto scratch = TestDir("status-file");
	auto f = new Fixture(scratch.path);
	scope (exit) f.close();
	auto bridge = buildPath(scratch.path, "bridge");
	mkdir(bridge);
	f.sharedPath = bridge ~ "/../task/STATUS.md";
	f.subscribe();
	f.hub.subscribe(f.observer.client, f.sharedTid, Nullable!HistoryOperations.init, 1);
	assert(f.service.watchCount() == 0);

	mkdir(f.dir);
	f.service.taskDirMayExist();
	assert(f.service.watchCount() == 1);
	write(f.path, "shared through both paths");
	f.run({
		assert(f.takeUpdate().get.text.get == "shared through both paths");
		assert(f.observer.sent.length == 1);
		auto update = jsonParse!TaskStatusFileMessage(f.observer.sent[0]);
		assert(update.type == "task_status_file" && update.tid == f.sharedTid);
		assert(update.status_file.get.path == f.sharedPath);
		assert(update.status_file.get.text.get == "shared through both paths");
	});
}

@("A deleted task directory clears status and can be watched again")
unittest
{
	auto scratch = TestDir("status-file");
	auto f = new Fixture(scratch.path);
	scope (exit) f.close();
	mkdir(f.dir);
	write(f.path, "before removal");
	f.service.snapshot(f.tid);
	f.subscribe();

	rmdirRecurse(f.dir);
	mkdir(f.dir);
	f.service.taskDirMayExist();
	bool completed;
	afterStatusFileEvents(f.service, {
		assert(f.takeUpdate().isNull);
		assert(f.service.watchCount() == 1);
		write(f.path, "after recreation");
		afterStatusFileEvents(f.service, {
			assert(f.takeUpdate().get.text.get == "after recreation");
			f.close();
			completed = true;
		});
	});
	socketManager.loop();
	assert(completed);
}

@("Tasks sharing a directory retain its watch until both unsubscribe")
unittest
{
	auto scratch = TestDir("status-file");
	auto f = new Fixture(scratch.path);
	scope (exit) f.close();
	mkdir(f.dir);
	f.service.snapshot(f.tid);
	f.service.snapshot(f.sharedTid);
	f.subscribe();
	f.hub.subscribe(f.observer.client, f.sharedTid, Nullable!HistoryOperations.init, 1);
	assert(f.service.watchCount() == 1);

	write(f.path, "shared");
	bool completed;
	afterStatusFileEvents(f.service, {
		assert(f.takeUpdate().get.text.get == "shared");
		assert(f.observer.sent.length == 1);
		auto update = jsonParse!TaskStatusFileMessage(f.observer.sent[0]);
		assert(update.type == "task_status_file" && update.tid == f.sharedTid);
		assert(update.status_file.get.text.get == "shared");
		f.observer.sent = null;

		f.hub.unsubscribe(f.observer.client, f.sharedTid);
		assert(f.service.watchCount() == 1);
		write(f.path, "remaining subscriber");
		afterStatusFileEvents(f.service, {
			assert(f.takeUpdate().get.text.get == "remaining subscriber");
			assert(f.observer.sent.length == 0);
			f.hub.unsubscribe(f.socket.client, f.tid);
			assert(f.service.watchCount() == 0 && !f.service.hasWatcher());
			write(f.path, "after unsubscribe");
			f.close();
			completed = true;
		});
	});
	socketManager.loop();
	assert(completed && f.socket.sent.length == 0 && f.observer.sent.length == 0);
}

@("A virtual task has no status file and does not start a watcher")
unittest
{
	auto scratch = TestDir("status-file");
	auto f = new Fixture(scratch.path);
	scope (exit) f.close();
	mkdir(f.dir);
	write(f.path, "physical task only");

	assert(f.service.snapshot(f.virtualTid).isNull);
	f.subscribe(f.virtualTid);
	assert(f.service.watchCount() == 0 && !f.service.hasWatcher());
	assert(f.socket.sent.length == 0);
}
