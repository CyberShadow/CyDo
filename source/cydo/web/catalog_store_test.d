module cydo.web.catalog_store_test;

version (unittest):

import cydo.web.catalog_store : CatalogStore;

@("Catalog entries keep the revision of their latest update")
unittest
{
	CatalogStore.Entry first, second;
	first.row.tid = 1;
	second.row.tid = 2;
	auto store = new CatalogStore("test", [first, second]);

	assert(store.rev == 0 && (1 in store).lastRev == 0 && (2 in store).lastRev == 0);
	first.row.title = "Renamed";
	assert(store.upsert(first) == 1);
	assert((1 in store).lastRev == 1 && (2 in store).lastRev == 0);

	second.row.title = "Other title";
	assert(store.upsert(second) == 2);
	assert((1 in store).lastRev == 1 && (2 in store).lastRev == 2);

	assert(store.tombstone(2) == 3 && store.rev == 3);
	assert((1 in store).lastRev == 1 && 2 !in store);
}

@("Catalog changes at the current revision are empty")
unittest
{
	CatalogStore.Entry entry;
	entry.row.tid = 1;
	auto store = new CatalogStore("test", []);
	auto base = store.upsert(entry);

	auto changes = store.changesSince("test", base);
	assert(changes.refusal == CatalogStore.Refusal.none);
	assert(changes.rev == base);
	assert(changes.changed.length == 0 && changes.deleted.length == 0);
}

@("Catalog changes include each updated task once and exclude older rows")
unittest
{
	CatalogStore.Entry first, second, third;
	first.row.tid = 1;
	second.row.tid = 2;
	third.row.tid = 3;
	auto store = new CatalogStore("test", [first, second]);

	second.row.title = "Renamed";
	auto base = store.upsert(second);
	first.row.title = "First edit";
	store.upsert(first);
	first.row.title = "Second edit";
	store.upsert(first);
	auto rev = store.upsert(third);

	import std.algorithm.sorting : sort;
	auto changes = store.changesSince("test", base);
	assert(changes.refusal == CatalogStore.Refusal.none);
	assert(changes.rev == rev);
	assert(changes.changed.sort.release == [1, 3]);
	assert(changes.deleted.length == 0);
}

@("Catalog changes include deletions strictly after the base")
unittest
{
	CatalogStore.Entry first, second;
	first.row.tid = 1;
	second.row.tid = 2;
	auto store = new CatalogStore("test", [first, second]);

	auto base = store.tombstone(1);
	auto rev = store.tombstone(2);

	auto changes = store.changesSince("test", base);
	assert(changes.refusal == CatalogStore.Refusal.none);
	assert(changes.rev == rev);
	assert(changes.changed.length == 0);
	assert(changes.deleted == [2]);
}

@("Catalog changes report a task created and deleted after the base as deleted")
unittest
{
	CatalogStore.Entry entry;
	entry.row.tid = 1;
	auto store = new CatalogStore("test", []);
	auto base = store.rev;
	store.upsert(entry);
	auto rev = store.tombstone(1);

	auto changes = store.changesSince("test", base);
	assert(changes.refusal == CatalogStore.Refusal.none);
	assert(changes.rev == rev);
	assert(changes.changed.length == 0);
	assert(changes.deleted == [1]);
}

@("Catalog changes refuse a base from another epoch")
unittest
{
	auto store = new CatalogStore("test", []);
	assert(store.changesSince("old", store.rev).refusal == CatalogStore.Refusal.epoch);
}

@("Catalog changes refuse a base ahead of the current revision")
unittest
{
	auto store = new CatalogStore("test", []);
	assert(store.changesSince("test", store.rev + 1).refusal == CatalogStore.Refusal.future);
}

@("Catalog changes retain the exact tombstone cap and advance the floor on eviction")
unittest
{
	CatalogStore.Entry first, second, third;
	first.row.tid = 1;
	second.row.tid = 2;
	third.row.tid = 3;
	auto store = new CatalogStore("test", [first, second, third], 2);

	auto base = store.rev;
	auto firstDeletion = store.tombstone(1);
	store.tombstone(2);

	import std.algorithm.sorting : sort;
	auto atCap = store.changesSince("test", base);
	assert(atCap.refusal == CatalogStore.Refusal.none);
	assert(atCap.deleted.sort.release == [1, 2]);

	auto rev = store.tombstone(3);
	assert(store.changesSince("test", base).refusal == CatalogStore.Refusal.floor);

	auto atFloor = store.changesSince("test", firstDeletion);
	assert(atFloor.refusal == CatalogStore.Refusal.none);
	assert(atFloor.rev == rev);
	assert(atFloor.deleted.sort.release == [2, 3]);
}

@("Catalog changes accept the size limit and refuse one more changed row")
unittest
{
	// Exercise both the 256-row minimum and the half-catalog limit.
	foreach (published; [257, 514])
	{
		auto seed = new CatalogStore.Entry[published];
		foreach (i, ref entry; seed)
			entry.row.tid = cast(int)i + 1;
		auto store = new CatalogStore("test", seed);
		auto base = store.rev;
		auto limit = published == 257 ? 256 : 257;
		foreach (ref entry; seed[0 .. limit])
		{
			entry.row.title = "Renamed";
			store.upsert(entry);
		}

		auto atLimit = store.changesSince("test", base);
		assert(atLimit.refusal == CatalogStore.Refusal.none);
		assert(atLimit.rev == store.rev);
		assert(atLimit.changed.length == limit);

		seed[limit].row.title = "Renamed";
		store.upsert(seed[limit]);
		assert(store.changesSince("test", base).refusal == CatalogStore.Refusal.size);
	}
}
