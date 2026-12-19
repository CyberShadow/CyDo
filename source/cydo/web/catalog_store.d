module cydo.web.catalog_store;

import std.typecons : Nullable;

import cydo.protocol : ImportUnavailableReason, TaskCatalogRow, TaskDetails;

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

struct AttentionTriple
{
	bool needed;
	string title;
	string body;
}

final class CatalogStore
{
	struct Entry
	{
		TaskCatalogRow row;
		TaskLaunchAvailability availability;
		AttentionTriple attention;
	}

	private struct StoredEntry
	{
		Entry value;
		TaskDetails* details;
	}
	private StoredEntry[int] entries;

	this(Entry[] seed)
	{
		foreach (entry; seed)
		{
			assert(entry.row.tid !in entries);
			store(entry);
		}
	}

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
		entries.require(entry.row.tid).value = entry;
	}

	void upsert(Entry entry, TaskDetails details)
	{
		store(entry);
		setDetails(entry.row.tid, details);
	}

	void setAttention(int tid, AttentionTriple attention)
	{
		auto entry = tid in entries;
		assert(entry !is null);
		entry.value.attention = attention;
	}

	void tombstone(int tid)
	{
		assert(tid in entries, "Catalog tombstone requires a published task");
		entries.remove(tid);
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
