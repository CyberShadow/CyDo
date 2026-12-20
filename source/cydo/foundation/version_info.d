module cydo.foundation.version_info;

import std.algorithm : all, startsWith;
import std.ascii : isDigit;
import std.exception : enforce;
import std.file : readText, thisExePath;
import cydo.foundation.platform.fs : exists = pathExists;
import std.path : buildPath, dirName;

string cydoVersion()
{
	static string value;
	if (value is null)
	{
		auto path = buildPath(thisExePath().dirName, "cydo-version.txt");
		if (!path.exists)
			return value = "unknown";

		auto text = readText(path);
		enum prefix = "0.0.";
		enforce(text.startsWith(prefix) && text.length > prefix.length
			&& (text.length == prefix.length + 1 || text[prefix.length] != '0')
			&& text[prefix.length .. $].all!isDigit,
			"Malformed CyDo version in " ~ path);
		value = text;
	}
	return value;
}
