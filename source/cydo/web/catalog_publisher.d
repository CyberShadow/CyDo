module cydo.web.catalog_publisher;

import core.time : MonoTime;
import std.algorithm : sort;
import std.logger : infof;
import std.string : format, representation;
import std.typecons : Nullable;

import ae.net.asockets : onNextTick, socketManager;
import ae.sys.data : Data;
import cydo.foundation.json : toJson;

import cydo.domain.tasks.model : CatalogObserver, TaskData;
import cydo.protocol : AttentionEntry, AttentionProject, AttentionSnapshotMessage, TaskAttentionMessage, TaskCatalogRow, TaskCatalogUpdatedMessage,
	TaskDeletedMessage, TaskDetails, TaskStatus, TaskUpdatedMessage;
import cydo.protocol.fingerprint : serverProtocolFingerprint;
import cydo.web.catalog_store : AttentionState, CatalogStore, TaskLaunchAvailability, catalogPublicationChecking;
import cydo.web.client_hub : ClientHub;

alias CatalogAvailability = TaskLaunchAvailability delegate(ref const TaskData);

struct CatalogPublisherHost
{
	TaskData* delegate(int) getTask;
	TaskCatalogRow delegate(ref TaskData, const TaskLaunchAvailability) row;
	CatalogAvailability delegate(size_t importOffers) batchAvailability;
	int[] delegate(int owner) dependents;
	Nullable!AttentionProject delegate(ref const TaskData) projectName;
	size_t delegate(int) childCountOf;
	size_t[int] delegate() allChildCounts;
	TaskDetails delegate(ref TaskData, TaskLaunchAvailability) details;
	void delegate(int tid) prepareTask;
	long delegate() draftImagesSeq;
	int[] delegate() visibleTids;
	ClientHub hub;
	/// Told of every status change and task removal; may be null.
	void delegate(int tid) taskChanged;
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

	version (unittest) size_t tombstoneCapForTest = 65_536;

	this(CatalogPublisherHost host) { this.host = host; }

	void seed(string epoch)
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
		version (unittest)
			store = new CatalogStore(epoch, entries, tombstoneCapForTest);
		else
			store = new CatalogStore(epoch, entries);
	}

	private CatalogStore.Entry snapshot(ref TaskData task, TaskLaunchAvailability availability)
	{
		return CatalogStore.Entry(
			host.row(task, availability),
			availability, attentionFor(task));
	}

	private AttentionState attentionFor(ref const TaskData task)
	{
		// The notification feed ignores titles and bodies when attention is clear.
		return task.needsAttention
			? AttentionState(true, task.title, task.notificationBody, host.projectName(task))
			: AttentionState.init;
	}

	@property bool isBuilding() const { return flushing; }
	@property bool isPreparing() const { return preparing; }

	@property bool hasPending() const { return dirty.length != 0; }

	override void taskChanged(int tid)
	{
		assert(store !is null, "Seed the catalog before marking tasks");
		assert(!flushing, "Task changed during catalog construction");
		if (host.taskChanged)
			host.taskChanged(tid);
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
		bool[int] checkedDetails;
		while (hasPending)
		{
			auto availability = prepareBatch();
			flushing = true;
			scope (exit) flushing = false;
			flushBatch(detailTid, availability, checkedDetails);
		}
		static if (catalogPublicationChecking)
			verifyCatalogStore(checkedDetails);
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

	private void flushBatch(int detailTid, TaskLaunchAvailability[int] availability,
		ref bool[int] checkedDetails)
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
			bool full;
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
			bool full = previous is null || entry.row.status != previous.row.status
				|| (task.status == TaskStatus.importable && entry.availability != previous.availability);
			auto storedDetails = store.storedDetails(tid);
			Nullable!TaskDetails details;
			if (full || !storedDetails.isNull || tid == detailTid)
			{
				details = Nullable!TaskDetails(host.details(*task, entry.availability));
				static if (catalogPublicationChecking)
					checkedDetails[tid] = true;
				if (!storedDetails.isNull && details != storedDetails)
					full = true;
				if (!full && storedDetails.isNull)
					store.setDetails(tid, details.get);
			}
			auto rowChanged = full || entry.row != previous.row;
			if (rowChanged || attentionChanged)
				changes ~= Change(tid, entry, details, false, full, attentionChanged, rowChanged);
			changedRows += rowChanged;
		}

		auto childCounts = changedRows > bulkChildCountThreshold ? host.allChildCounts() : null;
		foreach (ref change; changes)
		{
			auto tid = change.tid;
			if (change.deleted)
			{
				auto revision = store.tombstone(tid);
				host.hub.publishCatalog(toJson(TaskDeletedMessage("task_deleted", tid, revision)));
				continue;
			}
			if (change.rowChanged)
			{
				auto revision = store.upsert(change.entry, change.details);
				auto count = childCounts is null ? host.childCountOf(tid) : childCounts[tid];
				auto row = store.row(tid, count);
				auto imagesSeq = host.draftImagesSeq();
				if (change.full)
					host.hub.publishCatalog(toJson(TaskUpdatedMessage("task_updated", revision,
						imagesSeq, row, change.details.get)));
				else
					host.hub.publishCatalog(toJson(TaskCatalogUpdatedMessage("task_catalog_updated", revision,
						imagesSeq, row)));
			}
			else
				store.setAttention(tid, change.entry.attention);
			if (change.attentionChanged)
			{
				auto attention = change.entry.attention;
				auto entry = attentionEntry(tid, attention);
				if (!attention.needed)
					entry.project = host.projectName(*host.getTask(tid));
				host.hub.publishAttention(Data(toJson(TaskAttentionMessage("task_attention",
					tid, attention.needed, entry.title, entry.notificationBody, entry.project)).representation));
			}
		}
	}

	TaskCatalogRow[] rowsForBootstrap(int[] tids)
	{
		flush();
		static if (catalogPublicationChecking)
			verifyCatalogStore();
		auto children = host.allChildCounts();
		auto rows = new TaskCatalogRow[tids.length];
		foreach (i, tid; tids)
		{
			assert(tid in store, "Catalog row requires a published task");
			rows[i] = store.row(tid, children[tid]);
		}
		return rows;
	}

	CatalogStore.Changes changesSince(string epoch, long base)
	{
		flush();
		return store.changesSince(epoch, base);
	}

	TaskCatalogRow[] rowsForResume(int[] tids)
	{
		auto rows = new TaskCatalogRow[tids.length];
		foreach (i, tid; tids)
			rows[i] = store.row(tid, 0);
		return rows;
	}

	@property long rev() { flush(); return store.rev; }
	@property string epoch() { flush(); return store.epoch; }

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

	private static AttentionEntry attentionEntry(int tid, const AttentionState attention)
	{
		// D's JSON serializer emits null for a null string slice.
		return AttentionEntry(tid, attention.title.length ? attention.title : "",
			attention.body.length ? attention.body : "", attention.project);
	}

	AttentionSnapshotMessage attentionSnapshot()
	{
		flush();
		AttentionEntry[] entries;
		foreach (tid; store.tids)
		{
			const attention = (tid in store).attention;
			if (attention.needed)
				entries ~= attentionEntry(tid, attention);
		}
		return AttentionSnapshotMessage("attention_snapshot", serverProtocolFingerprint(), entries);
	}

	static if (catalogPublicationChecking)
	{
		private void verifyCatalogStore(bool[int] checkedDetails = null)
		{
			const alreadyFlushing = flushing;
			flushing = true;
			scope (exit) flushing = alreadyFlushing;
			CatalogPublicationChecking.verify(host, store, checkedDetails, &attentionFor);
		}

		private struct CatalogPublicationChecking
		{
			static void verify(ref CatalogPublisherHost host, CatalogStore store, bool[int] checkedDetails,
				AttentionState delegate(ref const TaskData) attentionFor)
			{
				auto ids = host.visibleTids();
				assert(ids.length == store.tids.length, "Unpublished catalog change: task count");
				foreach (tid; ids)
				{
					auto task = host.getTask(tid);
					auto published = tid in store;
					assert(published !is null, format!"Unpublished catalog change for task %d: missing row"(tid));
					auto current = host.row(*task, published.availability);
					static foreach (i; 0 .. TaskCatalogRow.tupleof.length)
					{
						// task_dir templates can read files that have no catalog change event.
						static if (__traits(identifier, current.tupleof[i]) != "effective_cwd"
							&& __traits(identifier, current.tupleof[i]) != "childCount"
							&& __traits(identifier, current.tupleof[i]) != "browse_only")
						if (current.tupleof[i] != published.row.tupleof[i])
							assert(false, format!"Unpublished catalog change for task %d: %s (current %s, published %s, project %s)"(
								tid, __traits(identifier, current.tupleof[i]), current.tupleof[i], published.row.tupleof[i], task.projectPath));
					}
					assert(attentionFor(*task) == published.attention, format!"Unpublished catalog change for task %d: attention"(tid));
					auto storedDetails = store.storedDetails(tid);
					if (!storedDetails.isNull && tid !in checkedDetails)
					{
						TaskLaunchAvailability availability;
						if (current.status == TaskStatus.importable)
							availability.importDestinations = Nullable!(string[])(null);
						// Import history file availability is probed during preparation.
						// The file has no catalog change event, so these details use that observation.
						auto details = host.details(*task, availability);
						static foreach (i; 0 .. TaskDetails.tupleof.length)
							static if (__traits(identifier, details.tupleof[i]) != "import_workspaces"
								&& __traits(identifier, details.tupleof[i]) != "import_unavailable_reason")
								if (details.tupleof[i] != storedDetails.get.tupleof[i])
									assert(false, format!"Unpublished catalog change for task %d: details: %s (current %s, published %s)"(
										tid, __traits(identifier, details.tupleof[i]), details.tupleof[i], storedDetails.get.tupleof[i]));
					}
				}
			}
		}
	}
}
