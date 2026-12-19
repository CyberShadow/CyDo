module cydo.web.catalog_publisher;

debug version = CatalogPublicationChecking;
else version (unittest) version = CatalogPublicationChecking;

import core.time : MonoTime;
import std.algorithm : sort;
import std.logger : infof;
import std.string : representation;
import std.typecons : Nullable;

import ae.net.asockets : onNextTick, socketManager;
import ae.sys.data : Data;
import cydo.foundation.json : toJson;

import cydo.domain.tasks.model : CatalogObserver, TaskData;
import cydo.protocol : TaskAttentionMessage, TaskCatalogRow,
	TaskDeletedMessage, TaskDetails, TaskStatus, TaskUpdatedMessage;
import cydo.web.catalog_store : AttentionTriple, CatalogStore, TaskLaunchAvailability;
import cydo.web.client_hub : ClientHub;

alias CatalogAvailability = TaskLaunchAvailability delegate(ref const TaskData);

struct CatalogPublisherHost
{
	TaskData* delegate(int) getTask;
	TaskCatalogRow delegate(ref TaskData, const TaskLaunchAvailability) row;
	CatalogAvailability delegate(size_t importOffers) batchAvailability;
	int[] delegate(int owner) dependents;
	size_t delegate(int) childCountOf;
	size_t[int] delegate() allChildCounts;
	TaskDetails delegate(ref TaskData, TaskLaunchAvailability) details;
	void delegate(int tid) prepareTask;
	long delegate() draftImagesSeq;
	int[] delegate() visibleTids;
	ClientHub hub;
}

final class CatalogPublisher : CatalogObserver
{
	private CatalogPublisherHost host;
	private CatalogStore store;
	private bool[int] dirtyTids;
	private int[] dirty;
	private bool flushScheduled;
	private bool flushing;
	private bool preparing;
	// At 60,000 tasks the bulk pass overtakes repeated single-parent scans here.
	private enum bulkChildCountThreshold = 16;

	this(CatalogPublisherHost host) { this.host = host; }

	void seed()
	{
		assert(store is null);
		auto tids = host.visibleTids();
		if (host.prepareTask)
			foreach (tid; tids)
				host.prepareTask(tid);
		auto entries = new CatalogStore.Entry[tids.length];
		size_t importOffers;
		foreach (tid; tids)
			importOffers += host.getTask(tid).status == TaskStatus.importable;
		auto availability = host.batchAvailability(importOffers);
		foreach (i, tid; tids)
			entries[i].availability = availability(*host.getTask(tid));
		foreach (i, tid; tids)
			entries[i] = snapshot(*host.getTask(tid), entries[i].availability);
		store = new CatalogStore(entries);
	}

	private CatalogStore.Entry snapshot(ref TaskData task, TaskLaunchAvailability availability)
	{
		return CatalogStore.Entry(
			host.row(task, availability),
			availability, attentionFor(task));
	}

	private static AttentionTriple attentionFor(ref const TaskData task)
	{
		// The notification feed ignores titles and bodies when attention is clear.
		return task.needsAttention
			? AttentionTriple(true, task.title, task.notificationBody)
			: AttentionTriple.init;
	}

	@property bool isBuilding() const { return flushing; }
	@property bool isPreparing() const { return preparing; }

	@property bool hasPending() const { return dirty.length != 0; }

	override void taskChanged(int tid)
	{
		assert(store !is null, "Seed the catalog before marking tasks");
		assert(!flushing, "Task changed during catalog construction");
		if (markDirty(tid) && host.dependents)
			foreach (dependent; host.dependents(tid))
				markDirty(dependent);
		if (flushScheduled || !hasPending)
			return;
		flushScheduled = true;
		onNextTick(socketManager, {
			flushScheduled = false;
			flush();
		});
	}

	private bool markDirty(int tid)
	{
		if (tid in dirtyTids)
			return false;
		dirtyTids[tid] = true;
		dirty ~= tid;
		return true;
	}

	void taskChangedAll()
	{
		foreach (tid; host.visibleTids())
			taskChanged(tid);
	}

	void flush()
	{
		flushPending(0);
	}

	private void flushPending(int detailTid)
	{
		assert(store !is null, "Seed the catalog before flushing");
		assert(!flushing && !preparing, "WebSocket send during catalog construction");
		if (!hasPending)
			return;
		const batchSize = dirty.length;
		const measure = batchSize >= 60_000;
		const started = measure ? MonoTime.currTime : MonoTime.init;
		while (hasPending)
		{
			auto availability = prepareBatch();
			flushing = true;
			scope (exit) flushing = false;
			flushBatch(detailTid, availability);
		}
		if (measure)
			infof("catalog flush tids=%d elapsed_us=%d",
				batchSize, (MonoTime.currTime - started).total!"usecs");
	}

	private TaskLaunchAvailability[int] prepareBatch()
	{
		preparing = true;
		scope (exit) preparing = false;
		// Loading a project snapshot can mark more rows before construction.
		if (host.prepareTask)
			for (size_t i; i < dirty.length; ++i)
				if (auto task = host.getTask(dirty[i]))
					if (!task.catalogPending)
						host.prepareTask(task.tid);

		int[] candidates;
		size_t importOffers;
		foreach (tid; dirty)
			if (auto task = host.getTask(tid))
				if (!task.catalogPending)
				{
					candidates ~= tid;
					importOffers += task.status == TaskStatus.importable;
				}

		auto availability = host.batchAvailability(importOffers);
		TaskLaunchAvailability[int] prepared;
		foreach (tid; candidates)
			prepared[tid] = availability(*host.getTask(tid));
		return prepared;
	}

	private void flushBatch(int detailTid, TaskLaunchAvailability[int] availability)
	{
		auto pending = dirty;
		dirty = null;
		dirtyTids = null;
		sort(pending);

		struct Change
		{
			int tid;
			CatalogStore.Entry entry;
			Nullable!TaskDetails details;
			bool deleted;
			bool attentionChanged;
			bool rowChanged;
		}
		Change[] changes;
		size_t changedRows;
		foreach (tid; pending)
		{
			auto previous = tid in store;
			auto task = host.getTask(tid);
			if (task is null || task.catalogPending)
			{
				if (previous !is null)
					changes ~= Change(tid: tid, deleted: true);
				continue;
			}

			auto entry = snapshot(*task, availability[tid]);
			auto attentionChanged = previous is null ? entry.attention.needed : entry.attention != previous.attention;
			bool rowChanged = previous is null || entry.row != previous.row
				|| (task.status == TaskStatus.importable && entry.availability != previous.availability);
			auto storedDetails = store.storedDetails(tid);
			Nullable!TaskDetails details;
			if (rowChanged || !storedDetails.isNull || tid == detailTid)
			{
				details = Nullable!TaskDetails(host.details(*task, entry.availability));
				if (!storedDetails.isNull && details != storedDetails)
					rowChanged = true;
				if (!rowChanged && storedDetails.isNull)
					store.setDetails(tid, details.get);
			}
			if (rowChanged || attentionChanged)
				changes ~= Change(tid, entry, details, false, attentionChanged, rowChanged);
			changedRows += rowChanged;
		}

		auto childCounts = changedRows > bulkChildCountThreshold ? host.allChildCounts() : null;
		foreach (ref change; changes)
		{
			auto tid = change.tid;
			if (change.deleted)
			{
				store.tombstone(tid);
				host.hub.publishCatalog(toJson(TaskDeletedMessage("task_deleted", tid)));
				continue;
			}
			if (change.rowChanged)
			{
				store.upsert(change.entry, change.details.get);
				auto count = childCounts is null ? host.childCountOf(tid) : childCounts[tid];
				host.hub.publishCatalog(toJson(TaskUpdatedMessage("task_updated", host.draftImagesSeq(),
					store.row(tid, count), change.details.get)));
			}
			else
				store.setAttention(tid, change.entry.attention);
			if (change.attentionChanged)
			{
				auto attention = change.entry.attention;
				host.hub.publishAttention(Data(toJson(TaskAttentionMessage("task_attention",
					tid, attention.needed, attention.title, attention.body)).representation));
			}
		}
	}

	TaskDetails detailsFor(int tid)
	{
		markDirty(tid);
		flushPending(tid);
		assert(tid in store, "Task details require a published catalog row");
		return store.storedDetails(tid).get;
	}

	version (unittest) bool hasStoredDetailsForTest(int tid)
	{
		return !store.storedDetails(tid).isNull;
	}

	int[] attentionTids()
	{
		flush();
		int[] tids;
		foreach (tid; store.tids)
			if ((tid in store).attention.needed)
				tids ~= tid;
		return tids;
	}

}
