module cydo.runtime.config.paths;

import std.path : buildPath;

public import cydo.foundation.platform.fs : resolveConfigDir = userConfigDir;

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

unittest
{
	import cydo.foundation.testing : ScopedEnv;
	import std.exception : assertThrown;

	foreach (home; [cast(string) null, "", "relative/home"])
	{
		auto env = ScopedEnv(["HOME": home]);
		assertThrown(resolveConfigDir());
	}
}
