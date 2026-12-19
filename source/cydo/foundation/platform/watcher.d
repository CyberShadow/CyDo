module cydo.foundation.platform.watcher;

enum WatchEvents : uint
{
	create = 1 << 0,
	remove = 1 << 1,
	movedFrom = 1 << 2,
	movedTo = 1 << 3,
	modify = 1 << 4,
	closeWrite = 1 << 5,
	attributes = 1 << 6,
	overflow = 1 << 7,
	isDirectory = 1 << 8,
	watchEnded = 1 << 9,
}

alias SharedWatchHandler = void delegate(in char[] name);

struct WatchId
{
	private int value = -1;
}

alias WatchHandler = void delegate(WatchId id, in char[] name, WatchEvents events);

version (linux)
{
	version (unittest) import cydo.foundation.testing : TestDir;

	import ae.sys.inotify : INotify, iNotify;

	private struct EventMapping
	{
		WatchEvents event;
		INotify.Mask native;
	}

	private immutable EventMapping[] eventMap = [
		EventMapping(WatchEvents.create, INotify.Mask.create),
		EventMapping(WatchEvents.remove, INotify.Mask.remove),
		EventMapping(WatchEvents.movedFrom, INotify.Mask.movedFrom),
		EventMapping(WatchEvents.movedTo, INotify.Mask.movedTo),
		EventMapping(WatchEvents.modify, INotify.Mask.modify),
		EventMapping(WatchEvents.closeWrite, INotify.Mask.closeWrite),
		EventMapping(WatchEvents.attributes, INotify.Mask.attrib),
		EventMapping(WatchEvents.overflow, INotify.Mask.qOverflow),
		EventMapping(WatchEvents.isDirectory, INotify.Mask.isDir),
		EventMapping(WatchEvents.watchEnded, INotify.Mask.ignored),
	];

	private INotify.Mask nativeMask(WatchEvents events)
	{
		auto mask = cast(INotify.Mask) 0;
		foreach (mapping; eventMap)
			if (events & mapping.event)
				mask |= mapping.native;
		return mask;
	}

	private WatchEvents watchEvents(INotify.Mask mask)
	{
		auto events = cast(WatchEvents) 0;
		foreach (mapping; eventMap)
			if (mask & mapping.native)
				events |= mapping.event;
		return events;
	}

	/// Ref-counting wrapper around ae's global iNotify.
	///
	/// Linux's inotify_add_watch returns the same watch descriptor when the
	/// same path is watched twice on the same fd.  ae's INotify assumes a
	/// 1:1 mapping from WD to handler, so duplicate adds would overwrite
	/// the first handler and corrupt the active-handler count.
	///
	/// This wrapper deduplicates: multiple consumers can watch the same path
	/// and each gets their own callback via fan-out.  The kernel watch is
	/// created on first add and removed when the last consumer unregisters.

	struct SharedWatcher
	{
		/// Opaque handle identifying a single consumer's watch registration.
		static struct Handle
		{
			private size_t id;
		}

		/// Register a watch.  If the same path is already watched (must use
		/// the same mask), the handler joins the existing kernel watch.
		Handle add(string path, WatchEvents mask, SharedWatchHandler handler)
		{
			assert(handler);
			auto id = nextId++;

			if (auto g = path in groups)
			{
				assert(g.mask == mask,
					"Cannot watch same path with different masks");
				g.entries ~= Entry(id, handler);
				g.activeCount++;
			}
			else
			{
				auto wd = iNotify.add(path, nativeMask(mask),
					(in char[] name, INotify.Mask, uint)
					{
						dispatchEvent(path, name);
					}
				);
				groups[path] = Group(wd, mask, [Entry(id, handler)], 1);
			}
			idPath[id] = path;
			return Handle(id);
		}

		/// Unregister a watch handle.  The kernel watch is removed when the
		/// last consumer for that path unregisters.
		void remove(Handle handle)
		{
			auto ppath = handle.id in idPath;
			assert(ppath !is null, "Invalid watch handle");
			auto path = *ppath;
			idPath.remove(handle.id);

			auto g = path in groups;
			assert(g !is null);

			foreach (ref e; g.entries)
			{
				if (e.id == handle.id)
				{
					assert(e.handler !is null, "Watch handle already removed");
					e.handler = null;
					break;
				}
			}

			g.activeCount--;
			if (g.activeCount == 0)
			{
				iNotify.remove(g.wd);
				groups.remove(path);
			}
		}

	private:

		struct Entry
		{
			size_t id;
			SharedWatchHandler handler; // null = tombstone
		}

		struct Group
		{
			INotify.WatchDescriptor wd;
			WatchEvents mask;
			Entry[] entries;
			size_t activeCount;
		}

		Group[string] groups;
		string[size_t] idPath; // handle id → path (for remove lookup)
		size_t nextId;

		void dispatchEvent(string path, in char[] name)
		{
			auto g = path in groups;
			if (g is null)
				return;

			foreach (i; 0 .. g.entries.length)
			{
				if (g.entries[i].handler !is null)
					g.entries[i].handler(name);
				// Handler may have called remove(); re-check group
				g = path in groups;
				if (g is null)
					return;
			}
		}
	}

	/// A private inotify instance that reports kernel watch descriptors as-is.
	/// Adding an already-watched inode returns its existing descriptor.
	final class BatchWatcher
	{
		import core.sys.linux.sys.inotify : inotify_add_watch, inotify_event, inotify_init1,
			inotify_rm_watch, IN_CLOEXEC, IN_NONBLOCK;
		import core.stdc.errno : errno, EINVAL;
		import std.exception : enforce, errnoEnforce;
		import std.string : indexOf, toStringz;

		import ae.net.asockets : Data, FileConnection;

		private int fd;
		private FileConnection conn;
		private WatchHandler handler;
		private void delegate() batchHandler;

		this(WatchHandler handler,
			void delegate() batchHandler)
		{
			this.handler = handler;
			this.batchHandler = batchHandler;
			fd = inotify_init1(IN_NONBLOCK | IN_CLOEXEC);
			errnoEnforce(fd >= 0, "inotify_init1");
			conn = new FileConnection(fd);
			conn.handleReadData = &onReadData;
		}

		private void onReadData(Data data)
		{
			while (data.length)
				data.enter((scope contents) {
					enforce(data.length >= inotify_event.sizeof, "Incomplete inotify event");
					auto event = cast(const(inotify_event)*) contents.ptr;
					auto end = inotify_event.sizeof + event.len;
					enforce(data.length >= end, "Incomplete inotify name");
					auto name = cast(const(char)[]) contents[inotify_event.sizeof .. end];
					auto nul = name.indexOf('\0');
					if (nul >= 0)
						name = name[0 .. nul];
					handler(WatchId(event.wd), name, watchEvents(cast(INotify.Mask) event.mask));
					data = data[end .. $];
				});
			batchHandler();
		}

		WatchId add(string path, WatchEvents events, bool directoryOnly = false)
		{
			auto mask = nativeMask(events);
			if (directoryOnly)
				mask |= INotify.Mask.onlyDir;
			auto wd = inotify_add_watch(fd, path.toStringz, mask);
			errnoEnforce(wd >= 0, "inotify_add_watch: " ~ path);
			return WatchId(wd);
		}

		void remove(WatchId id)
		{
			auto result = inotify_rm_watch(fd, id.value);
			errnoEnforce(result == 0 || errno == EINVAL, "inotify_rm_watch");
		}

		/// Return queued, unread bytes for tests that synchronize on delivery.
		version (unittest) size_t pendingBytes()
		{
			import core.sys.posix.sys.ioctl : FIONREAD, ioctl;

			int count;
			errnoEnforce(ioctl(fd, FIONREAD, &count) == 0, "inotify FIONREAD");
			return count;
		}

		void close()
		{
			conn.disconnect();
		}
	}

	unittest
	{
		import std.file : mkdir, mkdirRecurse, rmdir, rmdirRecurse, symlink, tempDir;
		import std.path : buildPath;

		auto rootScratch = TestDir("io");
		auto root = buildPath(rootScratch.path, "cydo-test-kernel-inotify");
		auto dir = buildPath(root, "dir");
		auto link = buildPath(root, "link");
		mkdirRecurse(dir);
		scope (exit) rmdirRecurse(root);
		symlink(dir, link);

		auto kernel = new BatchWatcher((WatchId id, in char[] name, WatchEvents events) {}, {});
		scope (exit) kernel.close();
		enum mask = WatchEvents.create;
		auto wd = kernel.add(dir, mask, true);
		assert(kernel.add(link, mask, true) == wd);
		assert(kernel.pendingBytes() == 0);
		auto child = buildPath(dir, "child");
		mkdir(child);
		assert(kernel.pendingBytes() > 0);
		rmdir(child);
		rmdir(dir);
		kernel.remove(wd);
	}
}
else version (Windows)
{
	struct SharedWatcher
	{
		static struct Handle
		{
			private size_t id;
		}

		Handle add(string path, WatchEvents mask, SharedWatchHandler handler);
		void remove(Handle handle);
	}

	final class BatchWatcher
	{
		this(WatchHandler handler, void delegate() batchHandler);
		WatchId add(string path, WatchEvents events, bool directoryOnly = false);
		void remove(WatchId id);
		void close();
	}
}
