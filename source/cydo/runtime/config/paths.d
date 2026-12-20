module cydo.runtime.config.paths;

import std.path : buildPath;

public import cydo.foundation.platform.fs : resolveConfigDir = userConfigDir;

string userDatabasePath()
{
	import cydo.foundation.platform.fs : userStateDir;

	auto path = buildPath(userStateDir(), "cydo.db");
	version (Posix)
	{
		import std.file : exists;
		import std.logger : warningf;

		enum legacy = "data/cydo.db";
		if (exists(legacy))
		{
			warningf("Warning: using legacy database at data/cydo.db — move it to %s to silence this warning",
				path);
			return legacy;
		}
	}
	return path;
}

string configPath(string configDir)
{
	return buildPath(configDir, "config.yaml");
}

string userTaskTypesPath(string configDir)
{
	return buildPath(configDir, "task-types.yaml");
}

string userDefsDir(string configDir)
{
	return buildPath(configDir, "defs");
}

version (Posix) unittest
{
	import cydo.foundation.testing : ScopedEnv;
	import std.exception : assertThrown;

	foreach (home; [cast(string) null, "", "relative/home"])
	{
		auto env = ScopedEnv(["HOME": home]);
		assertThrown(resolveConfigDir());
	}
}
