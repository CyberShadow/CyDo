module cydo.foundation.queue;

/// Shorten `items` to `newLength`, clearing vacated tail slots so the backing
/// block cannot retain references from removed entries.
void truncateClearing(T)(ref T[] items, size_t newLength)
{
	assert(newLength <= items.length);
	items[newLength .. $] = T.init;
	items = newLength ? items[0 .. newLength] : null;
}

/// Remove and return the first element of `queue`, clearing its backing slot so
/// the slice's array block cannot retain references from dequeued entries.
T popFrontClearing(T)(ref T[] queue)
{
	assert(queue.length > 0);
	auto front = queue[0];
	queue[0] = T.init;
	queue = queue.length > 1 ? queue[1 .. $] : null;
	return front;
}

/// Remove and return the last element of `queue`, clearing its backing slot.
T popBackClearing(T)(ref T[] queue)
{
	assert(queue.length > 0);
	auto back = queue[$ - 1];
	truncateClearing(queue, queue.length - 1);
	return back;
}

/// Remove and return `items[index]`, preserving order and clearing the vacated
/// tail slot.
T removeAtClearing(T)(ref T[] items, size_t index)
{
	assert(index < items.length);
	auto removed = items[index];
	foreach (i; index .. items.length - 1)
		items[i] = items[i + 1];
	truncateClearing(items, items.length - 1);
	return removed;
}

/// Compact `items` in place, dropping elements for which `pred` returns true
/// and clearing every vacated tail slot.
void removeIfClearing(alias pred, T)(ref T[] items)
{
	size_t kept;
	foreach (ref item; items)
		if (!pred(item))
			items[kept++] = item;
	truncateClearing(items, kept);
}

@("popFrontClearing clears class references and releases the backing block when drained")
unittest
{
	static final class Entry
	{
		int id;
		this(int id) { this.id = id; }
	}

	auto first = new Entry(1);
	auto second = new Entry(2);
	auto queue = [first, second];
	auto backing = queue;

	assert(popFrontClearing(queue) is first);
	assert(backing[0] is null);
	assert(backing[1] is second);
	assert(queue.length == 1 && queue[0] is second);

	assert(popFrontClearing(queue) is second);
	assert(backing[1] is null);
	assert(queue is null);
}

@("popFrontClearing clears structs holding references and delegates")
unittest
{
	static struct Item
	{
		string payload;
		void delegate() callback;
	}

	int calls;
	auto queue = [Item("large-payload", { ++calls; }), Item("next", null)];
	auto backing = queue;

	auto popped = popFrontClearing(queue);
	assert(popped.payload == "large-payload");
	popped.callback();
	assert(calls == 1);
	assert(backing[0] == Item.init);
	assert(backing[0].payload is null && backing[0].callback is null);
	assert(queue.length == 1 && queue[0].payload == "next");
}

@("popBackClearing, removeAtClearing, removeIfClearing and truncateClearing clear vacated slots")
unittest
{
	static final class Entry
	{
		int id;
		this(int id) { this.id = id; }
	}

	auto a = new Entry(1), b = new Entry(2), c = new Entry(3);

	auto backQueue = [a, b];
	auto backBacking = backQueue;
	assert(popBackClearing(backQueue) is b);
	assert(backQueue.length == 1 && backQueue[0] is a && backBacking[1] is null);
	assert(popBackClearing(backQueue) is a);
	assert(backQueue is null && backBacking[0] is null);

	auto atItems = [a, b, c];
	auto atBacking = atItems;
	assert(removeAtClearing(atItems, 1) is b);
	assert(atItems == [a, c] && atBacking[2] is null);
	assert(removeAtClearing(atItems, 0) is a);
	assert(atItems == [c] && atBacking[1] is null);
	assert(removeAtClearing(atItems, 0) is c);
	assert(atItems is null && atBacking[0] is null);

	auto predItems = [a, b, c];
	auto predBacking = predItems;
	removeIfClearing!(e => e.id != 2)(predItems);
	assert(predItems == [b] && predBacking[1] is null && predBacking[2] is null);
	removeIfClearing!(e => true)(predItems);
	assert(predItems is null && predBacking[0] is null);

	auto truncItems = [a, b, c];
	auto truncBacking = truncItems;
	truncateClearing(truncItems, 1);
	assert(truncItems == [a] && truncBacking[1] is null && truncBacking[2] is null);
	truncateClearing(truncItems, 0);
	assert(truncItems is null && truncBacking[0] is null);
}

@("clearing helpers reject out-of-range operations")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;

	int[] empty;
	assertThrown!AssertError(popFrontClearing(empty));
	assertThrown!AssertError(popBackClearing(empty));
	assertThrown!AssertError(removeAtClearing(empty, 0));
	assertThrown!AssertError(truncateClearing(empty, 1));
}
