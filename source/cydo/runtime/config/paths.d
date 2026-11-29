module cydo.runtime.config.paths;

import std.exception : enforce;
import std.path : buildPath, isAbsolute;
import std.process : environment;

string resolveConfigDir()
{
	auto home = environment.get("HOME");
	enforce(home.length > 0, "CyDo configuration requires a nonempty HOME");
	enforce(isAbsolute(home), "CyDo configuration requires an absolute HOME: " ~ home);
	return buildPath(home, ".config", "cydo");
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
