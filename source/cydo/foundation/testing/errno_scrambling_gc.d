module cydo.foundation.testing.errno_scrambling_gc;

version (unittest):

import core.stdc.errno : EBADF, errno;
import core.gc.gcinterface;
import core.memory : GCStats = GC;

extern (C) void gc_init();
extern (C) GC gc_getProxy() nothrow;
extern (C) void gc_setProxy(GC proxy);
extern (C) void gc_clrProxy();

final class ErrnoScramblingGC : GC
{
	private GC inner;
	private bool swapping; // gc_setProxy/gc_clrProxy re-register the inner GC's own roots/ranges
	this(GC inner) { this.inner = inner; }

	void enable() { inner.enable(); }
	void disable() { inner.disable(); }
	void collect() nothrow { inner.collect(); }
	void minimize() nothrow { inner.minimize(); }
	uint getAttr(void* p) nothrow { return inner.getAttr(p); }
	uint setAttr(void* p, uint m) nothrow { return inner.setAttr(p, m); }
	uint clrAttr(void* p, uint m) nothrow { return inner.clrAttr(p, m); }
	void* malloc(size_t s, uint b, const TypeInfo ti) nothrow { scope (exit) errno = EBADF; return inner.malloc(s, b, ti); }
	BlkInfo qalloc(size_t s, uint b, const scope TypeInfo ti) nothrow { scope (exit) errno = EBADF; return inner.qalloc(s, b, ti); }
	void* calloc(size_t s, uint b, const TypeInfo ti) nothrow { scope (exit) errno = EBADF; return inner.calloc(s, b, ti); }
	void* realloc(void* p, size_t s, uint b, const TypeInfo ti) nothrow { scope (exit) errno = EBADF; return inner.realloc(p, s, b, ti); }
	size_t extend(void* p, size_t mn, size_t mx, const TypeInfo ti) nothrow { scope (exit) errno = EBADF; return inner.extend(p, mn, mx, ti); }
	size_t reserve(size_t s) nothrow { return inner.reserve(s); }
	void free(void* p) nothrow @nogc { inner.free(p); }
	void* addrOf(void* p) nothrow @nogc { return inner.addrOf(p); }
	size_t sizeOf(void* p) nothrow @nogc { return inner.sizeOf(p); }
	BlkInfo query(void* p) nothrow { return inner.query(p); }
	GCStats.Stats stats() @safe nothrow @nogc { return inner.stats(); }
	GCStats.ProfileStats profileStats() @safe nothrow @nogc { return inner.profileStats(); }
	void addRoot(void* p) nothrow @nogc { if (!swapping) inner.addRoot(p); }
	void removeRoot(void* p) nothrow @nogc { if (!swapping) inner.removeRoot(p); }
	@property RootIterator rootIter() @nogc { return inner.rootIter; }
	void addRange(void* p, size_t sz, const TypeInfo ti) nothrow @nogc { if (!swapping) inner.addRange(p, sz, ti); }
	void removeRange(void* p) nothrow @nogc { if (!swapping) inner.removeRange(p); }
	@property RangeIterator rangeIter() @nogc { return inner.rangeIter; }
	void runFinalizers(const scope void[] seg) nothrow { inner.runFinalizers(seg); }
	bool inFinalizer() nothrow @nogc @safe { return inner.inFinalizer(); }
	ulong allocatedInCurrentThread() nothrow { return inner.allocatedInCurrentThread(); }
	void[] getArrayUsed(void* p, bool a = false) nothrow { return inner.getArrayUsed(p, a); }
	bool expandArrayUsed(void[] s, size_t n, bool a = false) nothrow @safe { return inner.expandArrayUsed(s, n, a); }
	size_t reserveArrayCapacity(void[] s, size_t r, bool a = false) nothrow @safe { return inner.reserveArrayCapacity(s, r, a); }
	bool shrinkArrayUsed(void[] s, size_t e, bool a = false) nothrow { return inner.shrinkArrayUsed(s, e, a); }
}

/// Run sequential unittest code with a process-wide allocation hook.
void withErrnoScramblingGC(scope void delegate() fn)
{
	// Initialize the collector before capturing its proxy.
	gc_init();
	auto inner = gc_getProxy();
	assert(cast(ErrnoScramblingGC) inner is null);
	auto proxy = new ErrnoScramblingGC(inner);
	proxy.swapping = true;
	gc_setProxy(proxy);
	proxy.swapping = false;
	scope (exit)
	{
		proxy.swapping = true;
		gc_clrProxy();
	}
	fn();
}
