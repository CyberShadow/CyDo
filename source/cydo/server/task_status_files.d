module cydo.server.task_status_files;

import core.stdc.errno : ENOENT, ENOTDIR;
import std.algorithm : any, remove;
import std.exception : ErrnoException;
import std.logger : warningf;
import std.path : dirName;
import std.string : representation;
import std.typecons : Nullable, nullable;
import std.utf : UTFException, validate;

import ae.sys.data : Data;
import cydo.domain.tasks.model : statusFileName;
import cydo.foundation.json : toJson;
import cydo.foundation.platform.fs : BoundedFileRead, FileKind, PathMetadata, inspectPathNoFollow,
	readBoundedRegularFileNoFollow;
import cydo.foundation.platform.watcher : BatchWatcher, WatchEvents, WatchId;
import cydo.protocol : TaskStatusFile, TaskStatusFileMessage;
import cydo.web.client_hub : ClientHub;

struct TaskStatusFilesHost
{
	ClientHub clientHub;
	string delegate(int tid) statusFilePath;
}

final class TaskStatusFiles
{
	private enum statusFileLimit = 64 * 1024;
	private TaskStatusFilesHost host_;
	private BatchWatcher kernel_;
	private int[][WatchId] watchedTids_;
	private WatchId[int] tidWatch_;
	private bool[int] wanted_;
	private enum Pending { read, absent }
	private Pending[int] pending_;
	private Nullable!TaskStatusFile[int] delivered_;

	this(TaskStatusFilesHost host)
	{
		host_ = host;
	}

	Nullable!TaskStatusFile snapshot(int tid)
	{
		auto value = readStatusFile(host_.statusFilePath(tid));
		// Keep the incoming snapshot and all existing subscribers on the same delivered value.
		if (tid in wanted_)
			publishIfChanged(tid, value);
		else
			delivered_[tid] = value;
		return value;
	}

	void subscriptionStarted(int tid)
	{
		if (tid in wanted_)
			return;
		wanted_[tid] = true;
		taskDirMayExist();
	}

	void subscriptionsEnded(int tid)
	{
		wanted_.remove(tid);
		pending_.remove(tid);
		delivered_.remove(tid);
		if (auto watch = tid in tidWatch_)
		{
			auto id = *watch;
			tidWatch_.remove(tid);
			auto tids = &watchedTids_[id];
			foreach (index, watchedTid; *tids)
				if (watchedTid == tid)
				{
					*tids = (*tids).remove(index);
					break;
				}
			if (!tids.length)
			{
				kernel_.remove(id);
				watchedTids_.remove(id);
			}
			closeEmptyWatcher();
		}
	}

	void taskDirMayExist()
	{
		foreach (tid; wanted_.byKey)
			if (tid !in tidWatch_)
			{
				auto path = host_.statusFilePath(tid);
				if (path !is null)
					tryWatch(tid, dirName(path));
				pending_.remove(tid);
				publishIfChanged(tid, readStatusFile(path));
			}
	}

	private void tryWatch(int tid, string directory)
	{
		enum mask = WatchEvents.create | WatchEvents.closeWrite | WatchEvents.movedTo
			| WatchEvents.movedFrom | WatchEvents.remove | WatchEvents.modify;
		try
		{
			if (kernel_ is null)
				kernel_ = new BatchWatcher(&onEvent, &flush);
			auto id = kernel_.add(directory, mask, true);
			watchedTids_[id] ~= tid;
			tidWatch_[tid] = id;
		}
		catch (ErrnoException e)
		{
			if (e.errno != ENOENT && e.errno != ENOTDIR)
				warningf("Could not watch STATUS.md for task %s: %s", tid, e.msg);
			closeEmptyWatcher();
		}
	}

	private void closeEmptyWatcher()
	{
		if (kernel_ !is null && watchedTids_.length == 0)
		{
			kernel_.close();
			kernel_ = null;
		}
	}

	private void onEvent(WatchId id, in char[] name, WatchEvents events)
	{
		if (events & WatchEvents.overflow)
		{
			// Overflow may have dropped watchEnded events. Rebuild the watches after the batch.
			watchedTids_ = null;
			tidWatch_ = null;
			foreach (tid; wanted_.byKey)
				pending_[tid] = Pending.read;
		}
		else if (auto tids = id in watchedTids_)
		{
			if (events & WatchEvents.watchEnded)
			{
				foreach (tid; *tids)
				{
					tidWatch_.remove(tid);
					pending_[tid] = Pending.read;
				}
				watchedTids_.remove(id);
			}
			else if (name == statusFileName)
				foreach (tid; *tids)
				{
					if (events & (WatchEvents.closeWrite | WatchEvents.movedTo))
						pending_[tid] = Pending.read;
					else if (events & (WatchEvents.remove | WatchEvents.movedFrom))
						pending_[tid] = Pending.absent;
					else if (events & WatchEvents.create)
					{
						PathMetadata entry;
						pending_[tid] = inspectPathNoFollow(host_.statusFilePath(tid), entry) == 0
							&& entry.kind != FileKind.file ? Pending.read : Pending.absent;
					}
					else if (events & WatchEvents.modify)
					{
						// A stale writer can emit modify under the old name after
						// replacement and delay publication until the next event.
						if (auto pending = tid in pending_)
							if (*pending == Pending.read)
								pending_.remove(tid);
					}
				}
		}
	}

	private void flush()
	{
		closeEmptyWatcher();
		if (pending_.byKey.any!(tid => tid !in tidWatch_))
			taskDirMayExist();
		auto pending = pending_;
		pending_ = null;
		// Respect the events in this batch. If a replacement occurs after the
		// kernel batch read, the file read can see an open writer. Snapshots and
		// watch reconciliation (including overflow) also read unconditionally.
		// The next close-write corrects these reads. Hard-link creation and
		// writes through other names or mmap may need a new event or snapshot.
		foreach (tid, disposition; pending)
			if (tid in wanted_)
				publishIfChanged(tid, disposition == Pending.absent
					? Nullable!TaskStatusFile.init : readStatusFile(host_.statusFilePath(tid)));
	}

	private void publishIfChanged(int tid, Nullable!TaskStatusFile value)
	{
		if (value == delivered_.get(tid, Nullable!TaskStatusFile.init))
			return;
		delivered_[tid] = value;
		host_.clientHub.sendToSubscribed(tid, Data(toJson(TaskStatusFileMessage(tid: tid,
			status_file: value)).representation));
	}

	private static Nullable!TaskStatusFile readStatusFile(string path)
	{
		if (path is null)
			return Nullable!TaskStatusFile.init;
		auto result = readBoundedRegularFileNoFollow(path, statusFileLimit);
		final switch (result.kind)
		{
		case BoundedFileRead.Kind.absent:
			return Nullable!TaskStatusFile.init;
		case BoundedFileRead.Kind.text:
			try
				validate(result.text);
			catch (UTFException)
				return nullable(TaskStatusFile(path: path, problem: nullable("is not valid UTF-8")));
			return nullable(TaskStatusFile(path: path, text: nullable(result.text)));
		case BoundedFileRead.Kind.problem:
			return nullable(TaskStatusFile(path: path, problem: nullable(result.problem)));
		}
	}

	version (unittest)
	{
		package(cydo) size_t watchCount() => watchedTids_.length;
		package(cydo) bool hasWatcher() => kernel_ !is null;
		package(cydo) size_t pendingBytes() => kernel_.pendingBytes();
	}
}
