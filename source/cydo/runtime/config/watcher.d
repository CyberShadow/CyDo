module cydo.runtime.config.watcher;

import core.stdc.errno : ENOENT, ENOTDIR;
import core.time : Duration, MonoTime, msecs;
import std.exception : ErrnoException;
import std.file : FileException;
import cydo.foundation.platform.fs : exists = pathExists;
import std.logger : warningf;
import std.path : baseName, buildPath, dirName;

import ae.sys.timing : mainTimer, setTimeout, TimerTask;

import cydo.foundation.platform.fs : FileKind, fileKindNoFollow, isMissingPathError, readLink;
import cydo.foundation.platform.path : directoryEntryPaths;
import cydo.foundation.platform.watcher : BatchWatcher, WatchEvents, WatchId;
import cydo.runtime.config : configPath;
import cydo.runtime.config.paths : userTaskTypesPath;

package(cydo):

struct ConfigWatcherHost
{
	void delegate() onConfigChanged;
	void delegate(string projectPath) onProjectConfigChanged;
	void delegate() onUserTaskTypesChanged;
}

/// Reconcile every read before attributing records.
/// Track exact dirent interest and per-scope directory ownership.
/// Attribute named content records to their final owners.
/// Append an incomplete event for losses or unobserved gains.
/// The last attributed content event sets the deadline. Metadata only schedules idle scopes.
/// Snapshot ownership and observation after each batch, with a registration baseline for new projects.
class ConfigWatcher
{
	package(cydo) enum watchMask = WatchEvents.create | WatchEvents.remove | WatchEvents.movedFrom | WatchEvents.movedTo
		| WatchEvents.modify | WatchEvents.closeWrite | WatchEvents.attributes;
	private enum completeMask = WatchEvents.closeWrite | WatchEvents.movedTo;
	private enum incompleteMask = WatchEvents.create | WatchEvents.remove | WatchEvents.movedFrom
		| WatchEvents.modify;

	package(cydo) enum Kind { config, userTaskTypes, project }

	package(cydo) static struct Scope
	{
		Kind kind;
		string project;
	}

	private static struct Interest
	{
		Scope[][string] named;
		Scope[] anyName;
	}

	package(cydo) static struct WatchEvent
	{
		WatchId wd;
		string name;
		WatchEvents mask;
	}

	private string configDir;
	private ConfigWatcherHost host_;
	private string customCssPath_;
	package(cydo) BatchWatcher kernel_;
	package(cydo) Interest[WatchId] interest_;
	private bool[WatchId][Scope] owned_;
	private bool[WatchId][Scope] baseline_;
	private bool[WatchId] observed_;
	version (unittest) package(cydo) void delegate(const(WatchEvent)[], MonoTime) batchObserver_;
	private bool[string] projects_;
	package(cydo) MonoTime[Scope] dirty_;
	private WatchEvent[] batch_;
	package(cydo) TimerTask flush_;
	private Duration graceDelay_;

	this(string configDir, ConfigWatcherHost host, Duration graceDelay = 100.msecs)
	{
		this.configDir = configDir;
		host_ = host;
		graceDelay_ = graceDelay;
	}

	void start(string customCssPath = null)
	{
		customCssPath_ = customCssPath;
		kernel_ = new BatchWatcher(&onEvent, &onBatch);
		if (!exists(configDir))
			warningf("Config directory %s does not exist, skipping config watch", configDir);
		reconcile();
		resetWindow();
	}

	void stop()
	{
		if (flush_ !is null)
			flush_.cancel();
		flush_ = null;
		kernel_.close();
		interest_ = null;
		owned_ = null;
		baseline_ = null;
		observed_ = null;
		batch_ = null;
		projects_ = null;
		dirty_ = null;
	}

	void watchCustomCss(string path)
	{
		if (path == customCssPath_)
			return;
		customCssPath_ = path;
		reconcile();
		// The current reload will read the newly registered stylesheet.
		baseline_[Scope(Kind.config)] = owned_[Scope(Kind.config)];
	}

	void ensureProjectWatch(string projectPath)
	{
		if (projectPath in projects_)
			return;
		projects_[projectPath] = true;
		reconcile();
		// The initial catalog load covers the new project's registration state.
		auto target = Scope(Kind.project, projectPath);
		baseline_[target] = owned_[target];
	}

private:
	Scope[] scopes()
	{
		Scope[] targets = [Scope(Kind.config), Scope(Kind.userTaskTypes)];
		foreach (project; projects_.byKey)
			targets ~= Scope(Kind.project, project);
		return targets;
	}

	void resetWindow()
	{
		baseline_ = owned_.dup;
		observed_ = null;
		foreach (wd; interest_.byKey)
			observed_[wd] = true;
	}

	void reconcile()
	{
		Interest[WatchId] next;
		bool[WatchId][Scope] nextOwned;
		foreach (target; scopes())
			nextOwned[target] = null;

		void watchDir(string dir, Scope target, string[] names...)
		{
			WatchId wd;
			if (!probe(dir, { wd = kernel_.add(dir, watchMask, true); }))
				return;
			nextOwned[target][wd] = true;
			auto interest = &next.require(wd);
			if (names.length == 0)
				interest.anyName ~= target;
			else
				foreach (name; names)
					interest.named[name] ~= target;
		}

		void follow(string path, Scope target, scope void delegate(string, Scope) onDir = null)
		{
			// Inspect the final target as well as up to 40 symlinks.
			enum maxSymlinks = 40;
			foreach (hop; 0 .. maxSymlinks + 1)
			{
				FileKind kind;
				if (!probe(path, { kind = fileKindNoFollow(path); }))
					return;
				if (kind == FileKind.directory)
				{
					if (onDir !is null)
						onDir(path, target);
					return;
				}
				if (kind != FileKind.symlink || hop == maxSymlinks)
					return;
				if (!probe(path, { path = buildPath(dirName(path), readLink(path)); }))
					return;
				// Inspect the last named component before the kernel follows it.
				while (path.length > 1)
				{
					if (path[$ - 1] == '/' || path[$ - 2 .. $] == "/.")
						path = path[0 .. $ - 1];
					else
						break;
				}
				watchDir(dirName(path), target, baseName(path));
			}
		}

		void packDir(string dir, Scope target)
		{
			watchDir(dir, target, "task-types.yaml");
			follow(buildPath(dir, "task-types.yaml"), target);
		}

		void packsDir(string dir, Scope target)
		{
			watchDir(dir, target);
			string[] entries;
			if (probe(dir, { entries = directoryEntryPaths(dir); }))
				foreach (entry; entries)
					follow(entry, target, &packDir);
		}

		void cydoDir(string dir, Scope target)
		{
			watchDir(dir, target, "task-types.yaml", "defs", "packs");
			follow(buildPath(dir, "task-types.yaml"), target);
			follow(buildPath(dir, "packs"), target, &packsDir);
		}

		auto cfgPath = configPath(configDir);
		auto cfgDir = dirName(cfgPath);
		auto config = Scope(Kind.config);
		auto user = Scope(Kind.userTaskTypes);
		watchDir(cfgDir, config, baseName(cfgPath));
		watchDir(cfgDir, user, "task-types.yaml", "packs");
		follow(cfgPath, config);
		if (customCssPath_ !is null)
		{
			watchDir(dirName(customCssPath_), config, baseName(customCssPath_));
			follow(customCssPath_, config);
		}
		follow(userTaskTypesPath(configDir), user);
		follow(buildPath(cfgDir, "packs"), user, &packsDir);
		foreach (project; projects_.keys)
		{
			auto target = Scope(Kind.project, project);
			watchDir(project, target, ".cydo");
			follow(buildPath(project, ".cydo"), target, &cydoDir);
		}

		foreach (wd; interest_.keys)
			if (wd !in next)
				kernel_.remove(wd);
		interest_ = next;
		owned_ = nextOwned;
	}

	package(cydo) void onEvent(WatchId wd, in char[] name, WatchEvents mask)
	{
		// A retired descriptor cannot become owned again in this watch lifetime.
		if ((mask & WatchEvents.overflow) || wd in interest_)
			batch_ ~= WatchEvent(wd, name.idup, mask);
	}

	package(cydo) void onBatch()
	{
		auto records = batch_;
		batch_ = null;
		reconcile();
		auto now = MonoTime.currTime();
		auto targets = scopes();

		void mark(Scope target, bool complete, bool metadataOnly = false)
		{
			if (metadataOnly)
				dirty_.require(target, now);
			else
				dirty_[target] = complete ? now : now + graceDelay_;
		}

		foreach (record; records)
		{
			if (record.mask & WatchEvents.overflow)
			{
				foreach (target; targets)
					mark(target, true);
				continue;
			}
			bool complete = (record.mask & completeMask) != 0;
			bool metadataOnly = !complete && !(record.mask & incompleteMask);
			if (record.name.length == 0 || (metadataOnly && !(record.mask & WatchEvents.attributes)))
				continue;
			if (auto interest = record.wd in interest_)
			{
				foreach (target; interest.named.get(record.name, null))
					mark(target, complete, metadataOnly);
				foreach (target; interest.anyName)
					mark(target, complete, metadataOnly);
			}
		}
		foreach (target; targets)
			if (structureUnordered(target))
				mark(target, false);
		resetWindow();
		version (unittest)
			if (batchObserver_ !is null)
				batchObserver_(records, now);
		scheduleFlush();
	}

	bool structureUnordered(Scope target)
	{
		auto before = baseline_[target];
		auto after = owned_[target];
		foreach (wd; before.byKey)
			if (wd !in after)
				return true;
		foreach (wd; after.byKey)
			if (wd !in before && wd !in observed_)
				return true;
		return false;
	}

	void scheduleFlush()
	{
		import std.algorithm : minElement;

		if (dirty_.length == 0)
			return;
		auto when = dirty_.byValue.minElement;
		if (flush_ is null)
		{
			flush_ = new TimerTask((_, __) { flush(); });
			mainTimer.add(flush_, when);
		}
		else if (when != flush_.when)
			flush_.restart(when);

		version (unittest)
			assert(flush_.when == dirty_.byValue.minElement,
				"flush timer was not armed at the earliest dirty deadline");
	}

	void flush()
	{
		flush_ = null;
		auto now = MonoTime.currTime();
		Scope[] ready;
		foreach (target, deadline; dirty_)
			if (deadline <= now)
				ready ~= target;
		foreach (target; ready)
			dirty_.remove(target);
		scheduleFlush();
		foreach (target; ready)
			final switch (target.kind)
			{
				case Kind.config: host_.onConfigChanged(); break;
				case Kind.userTaskTypes: host_.onUserTaskTypesChanged(); break;
				case Kind.project: host_.onProjectConfigChanged(target.project); break;
			}
	}

	static bool probe(string path, scope void delegate() query)
	{
		bool missing;
		string message;
		try
		{
			query();
			return true;
		}
		catch (FileException e)
		{
			missing = isMissingPathError(e.errno);
			message = e.msg;
		}
		catch (ErrnoException e)
		{
			missing = e.errno == ENOENT || e.errno == ENOTDIR;
			message = e.msg;
		}
		if (!missing)
			warningf("Could not watch configuration path %s: %s", path, message);
		return false;
	}
}

version (unittest) package(cydo) final class WatcherTestLifetime
{
	import core.sys.posix.unistd : close;

	private ConfigWatcher watcher;
	private TimerTask[] timers;
	int fd = -1;

	void start(ConfigWatcher active)
	{
		watcher = active;
		watcher.start();
	}

	void stop()
	{
		auto armed = watcher.flush_;
		scope (exit) if (armed !is null && armed.isWaiting()) armed.cancel();
		watcher.stop();
		watcher = null;
		assert(armed is null || !armed.isWaiting(), "stopping the watcher left its flush timer armed");
	}

	void defer(void delegate() callback, Duration delay)
	{
		timers ~= setTimeout(callback, delay);
	}

	void closeFile()
	{
		auto result = close(fd);
		fd = -1;
		assert(result == 0);
	}

	void dispose()
	{
		scope (exit) if (fd >= 0) closeFile();
		foreach (timer; timers)
			if (timer.isWaiting())
				timer.cancel();
		if (watcher !is null && watcher.kernel_ !is null)
			stop();
	}
}
