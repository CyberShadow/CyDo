module cydo.web.catalog_store;

import std.algorithm : reverse;
import std.typecons : Nullable;

import cydo.foundation.json : isOwnedJson;
import cydo.protocol : AttentionProject, ImportUnavailableReason, TaskCatalogRow, TaskDetails;

debug enum catalogPublicationChecking = true;
else version (unittest) enum catalogPublicationChecking = true;
else enum catalogPublicationChecking = false;

struct TaskLaunchAvailability
{
	bool nonOfferBrowseOnly;
	Nullable!(string[]) importDestinations;
	ImportUnavailableReason importUnavailableReason;

	bool browseOnly() const
	{
		return importDestinations.isNull ? nonOfferBrowseOnly : importDestinations.get.length == 0;
	}
}

struct AttentionState
{
	bool needed;
	string title;
	string body;
	Nullable!AttentionProject project;
}

final class CatalogStore
{
	struct Entry
	{
		TaskCatalogRow row;
		TaskLaunchAvailability availability;
		AttentionState attention;
		long lastRev;
	}

	enum Refusal { none, epoch, future, floor, size }

	struct Changes
	{
		long rev;
		int[] changed;
		int[] deleted;
		Refusal refusal;
	}

	private struct Tombstone
	{
		int tid;
		long rev;
	}

	static assert(isOwnedJson!Entry && isOwnedJson!TaskDetails
		&& isOwnedJson!Changes && isOwnedJson!Tombstone);

	private struct StoredEntry
	{
		Entry value;
		TaskDetails* details;
	}
	private StoredEntry[int] entries;
	private long revision;
	private long floor;
	private Tombstone[] tombstones;
	private size_t oldestTombstone;
	private immutable size_t tombstoneCap;
	static if (catalogPublicationChecking)
	{
		private struct Publication
		{
			int tid;
			TaskCatalogRow* row;
		}
		private Publication[] publications;
	}
	immutable string epoch;

	this(string epoch, Entry[] seed, size_t tombstoneCap = 65_536)
	{
		assert(tombstoneCap > 0);
		this.epoch = epoch;
		this.tombstoneCap = tombstoneCap;
		foreach (entry; seed)
		{
			assert(entry.row.tid !in entries);
			store(entry);
		}
	}

	@property long rev() const { return revision; }
	@property int[] tids() const { return entries.keys; }

	const(Entry)* opBinaryRight(string op : "in")(int tid) const
	{
		auto entry = tid in entries;
		return entry is null ? null : &entry.value;
	}

	private void store(Entry entry)
	{
		assert(entry.row.childCount == 0);
		entry.row.draft_images = entry.row.draft_images.dup;
		if (!entry.availability.importDestinations.isNull)
			entry.availability.importDestinations = entry.availability.importDestinations.get.dup;
		entries.require(entry.row.tid, StoredEntry(entry)).value = entry;
	}

	long upsert(Entry entry, Nullable!TaskDetails details = Nullable!TaskDetails.init)
	{
		entry.lastRev = ++revision;
		store(entry);
		if (!details.isNull)
			setDetails(entry.row.tid, details.get);
		static if (catalogPublicationChecking)
		{
			auto published = new TaskCatalogRow;
			*published = row(entry.row.tid, 0);
			publications ~= Publication(entry.row.tid, published);
		}
		return entry.lastRev;
	}

	void setAttention(int tid, AttentionState attention)
	{
		auto entry = tid in entries;
		assert(entry !is null);
		entry.value.attention = attention;
	}

	long tombstone(int tid)
	{
		assert(tid in entries, "Catalog tombstone requires a published task");
		entries.remove(tid);
		auto deleted = Tombstone(tid, ++revision);
		if (tombstones.length < tombstoneCap)
			tombstones ~= deleted;
		else
		{
			floor = tombstones[oldestTombstone].rev;
			tombstones[oldestTombstone] = deleted;
			oldestTombstone = (oldestTombstone + 1) % tombstoneCap;
		}
		static if (catalogPublicationChecking)
			publications ~= Publication(tid);
		return revision;
	}

	Changes changesSince(string offeredEpoch, long base)
	{
		if (offeredEpoch != epoch)
			return Changes(refusal: Refusal.epoch);
		if (base > revision)
			return Changes(refusal: Refusal.future);
		if (base < floor)
			return Changes(refusal: Refusal.floor);

		import std.algorithm : max;
		auto limit = max(256, entries.length / 2);
		Changes result = Changes(rev: revision);
		foreach (tid, ref entry; entries)
			if (entry.value.lastRev > base)
			{
				if (result.changed.length == limit)
					return Changes(refusal: Refusal.size);
				result.changed ~= tid;
			}

		foreach_reverse (offset; 0 .. tombstones.length)
		{
			auto deleted = tombstones[(oldestTombstone + offset) % tombstones.length];
			if (deleted.rev <= base)
				break;
			result.deleted ~= deleted.tid;
		}
		reverse(result.deleted);
		static if (catalogPublicationChecking)
			verifyChangesSince(base, result);
		return result;
	}

	static if (catalogPublicationChecking)
	private void verifyChangesSince(long base, ref const Changes result)
	{
		TaskCatalogRow*[int] replay;
		int[] deleted;
		foreach (ref publication; publications[cast(size_t)base .. $])
		{
			if (publication.row is null)
			{
				replay.remove(publication.tid);
				deleted ~= publication.tid;
			}
			else
				replay[publication.tid] = publication.row;
		}
		assert(result.rev == publications.length && result.deleted == deleted
			&& result.changed.length == replay.length, "Unpublished catalog change in resume");
		foreach (tid; result.changed)
		{
			auto expected = tid in replay;
			assert(expected !is null && **expected == entries[tid].value.row,
				"Unpublished catalog change in resume row");
			replay.remove(tid);
		}
	}

	TaskCatalogRow row(int tid, size_t childCount)
	{
		assert(tid in entries, "Catalog row requires a published task");
		auto result = entries[tid].value.row;
		result.childCount = childCount;
		result.draft_images = result.draft_images.dup;
		return result;
	}

	Nullable!TaskDetails storedDetails(int tid)
	{
		auto entry = tid in entries;
		if (entry is null || entry.details is null)
			return Nullable!TaskDetails.init;
		return Nullable!TaskDetails(copyDetails(*entry.details));
	}

	void setDetails(int tid, TaskDetails details)
	{
		auto entry = tid in entries;
		assert(entry !is null);
		if (entry.details is null)
			entry.details = new TaskDetails;
		*entry.details = copyDetails(details);
	}
	private static TaskDetails copyDetails(TaskDetails details)
	{
		if (!details.import_workspaces.isNull)
			details.import_workspaces = details.import_workspaces.get.dup;
		return details;
	}

}
