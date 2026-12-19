module cydo.runtime.launch.helper_jail;

import cydo.foundation.platform.features : Feature, requireFeature;

version (unittest) import cydo.foundation.testing : TestDir;

version (linux):

import cydo.runtime.launch.types : RuntimeDirBase;
import std.conv : to;
import std.exception : enforce;

import cydo.runtime.config : PathMode;
import cydo.runtime.launch.sandbox_paths : PlannedSandboxMount, SandboxPaths;
import cydo.runtime.launch.sandbox_resolver : isStrictlyInside, planMounts;
import cydo.runtime.launch.control_directory : prepareControlDirectory;

struct HelperJail
{
	SandboxPaths paths;
	ulong tmpfsBytes;
	string[string] env;
	string stdinFile;
	string stdoutLink;
}

string[] buildHelperJailCommand(const ref HelperJail jail, const string[] command, string bwrap, RuntimeDirBase runtimeBase)
{
	requireFeature(Feature.heicJail, "HEIC conversion");
	auto args = [bwrap, "--unshare-user", "--unshare-ipc", "--unshare-pid",
		"--unshare-net", "--unshare-uts", "--unshare-cgroup", "--disable-userns",
		"--die-with-parent", "--clearenv"];
	args ~= ["--size", jail.tmpfsBytes.to!string, "--tmpfs", "/tmp"];
	if (jail.stdinFile.length)
		args ~= ["--file", "0", jail.stdinFile];
	if (jail.stdoutLink.length)
		args ~= ["--proc", "/proc", "--symlink", "/proc/self/fd/1", jail.stdoutLink];

	void checkMountTarget(string destination)
	{
		foreach (directory; ["/tmp", jail.stdoutLink.length ? "/proc" : null])
			if (directory.length)
				enforce(destination != directory && !isStrictlyInside(directory, destination),
					"Helper jail runtime path " ~ destination ~ " conflicts with synthetic mount " ~ directory);
		foreach (file; [jail.stdinFile, jail.stdoutLink])
			if (file.length)
				enforce(destination != file && !isStrictlyInside(file, destination)
					&& !isStrictlyInside(destination, file),
					"Helper jail runtime path " ~ destination ~ " conflicts with staging path " ~ file);
	}

	auto plan = planMounts(jail.paths, null, null, prepareControlDirectory(runtimeBase),
		PlannedSandboxMount.init, (const ref PlannedSandboxMount mount) {
			enforce(mount.source == mount.destination,
				"Helper jail mount must bind host content: " ~ mount.destination);
			enforce(mount.mode == PathMode.ro,
				"Helper jail mount must be read-only: " ~ mount.destination);
		});
	foreach (mount; plan.mounts)
	{
		checkMountTarget(mount.destination);
		if (mount.mode == PathMode.empty_dir)
			args ~= ["--tmpfs", mount.destination, "--remount-ro", mount.destination];
		else
			args ~= ["--ro-bind", mount.source, mount.destination];
	}
	foreach (link; plan.symlinks)
	{
		checkMountTarget(link.location);
		args ~= ["--symlink", link.target, link.location];
	}
	if (jail.stdoutLink.length)
		args ~= ["--remount-ro", "/proc"];
	args ~= ["--remount-ro", "/"];
	foreach (key, value; jail.env)
		args ~= ["--setenv", key, value];
	return args ~ ["--chdir", "/tmp", "--"] ~ command;
}

unittest
{
	import std.algorithm : canFind, count, countUntil;
	import std.exception : collectException;
	import std.file : symlink;
	import std.path : buildPath;

	import ae.sys.file : realPath;
	import cydo.runtime.launch.sandbox_paths : PathAccess, SandboxPathOrigin, SandboxPathOriginKind;

	auto fixture = TestDir("hj");
	auto root = realPath(fixture.path);
	auto bwrap = buildPath(root, "bwrap");
	auto runtime = RuntimeDirBase(root, "cydo");

	auto first = realPath(fixture.sub("first"));
	auto second = realPath(fixture.sub("second"));
	auto link = buildPath(root, "link");
	symlink("second", link);
	auto jail = HelperJail(SandboxPaths.init, 4096, ["NAME": "value"]);
	auto origin = SandboxPathOrigin(SandboxPathOriginKind.launchRequirement, "helper", "test");
	jail.paths.require(first, PathAccess.ro, origin);
	jail.paths.require(link, PathAccess.ro, origin);

	auto command = [first ~ "/helper", "arg"];
	auto args = buildHelperJailCommand(jail, command, bwrap, runtime);
	foreach (flag; ["--unshare-user", "--unshare-ipc", "--unshare-pid",
		"--unshare-net", "--unshare-uts", "--unshare-cgroup", "--disable-userns",
		"--die-with-parent", "--clearenv"])
		assert(args.canFind(flag), flag);
	foreach (flag; ["--share-net", "--proc", "--dev", "--bind", "/home", "/etc", "/run", "/sys"])
		assert(!args.canFind(flag), flag);
	assert(args.count("--ro-bind") == 2);
	assert(args.canFind(["--ro-bind", first, first]));
	assert(args.canFind(["--ro-bind", second, second]));
	assert(args.count("--tmpfs") == 1);
	assert(args.canFind(["--symlink", "second", link]));
	assert(args.countUntil(["--size", "4096", "--tmpfs", "/tmp"]) < args.countUntil("--ro-bind"));
	auto tail = ["--remount-ro", "/",
		"--setenv", "NAME", "value", "--chdir", "/tmp", "--"] ~ command;
	assert(args[$ - tail.length .. $] == tail);

	jail.stdinFile = first;
	auto collision = collectException(buildHelperJailCommand(jail, command, bwrap, runtime));
	assert(collision !is null && collision.msg ==
		"Helper jail runtime path " ~ first ~ " conflicts with staging path " ~ first);

	HelperJail invalid;
	invalid.paths.set(first, PathMode.rw, origin);
	auto writable = collectException(buildHelperJailCommand(invalid, command, bwrap, runtime));
	assert(writable !is null && writable.msg == "Helper jail mount must be read-only: " ~ first);

	auto controlDirectory = prepareControlDirectory(runtime);
	HelperJail writableControlJail;
	writableControlJail.paths.set(controlDirectory, PathMode.rw, origin);
	auto writableControl = collectException(buildHelperJailCommand(writableControlJail, command, bwrap, runtime));
	assert(writableControl !is null
		&& writableControl.msg == "Helper jail mount must be read-only: " ~ controlDirectory);

	invalid.paths.set(first, PathMode.tmpfs, origin);
	auto synthetic = collectException(buildHelperJailCommand(invalid, command, bwrap, runtime));
	assert(synthetic !is null && synthetic.msg == "Helper jail mount must bind host content: " ~ first);
}
