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
