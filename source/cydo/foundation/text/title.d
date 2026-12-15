module cydo.foundation.text.title;

/// Truncate text to maxLen code points, collapsing whitespace and appending "…" if needed.
string truncateTitle(string text, size_t maxLen)
{
	import std.range : walkLength;
	import std.regex : ctRegex, replaceAll;
	import std.utf : byDchar, toUTFindex;

	auto cleaned = text.replaceAll(ctRegex!`\s+`, " ");
	if (cleaned.byDchar.walkLength <= maxLen)
		return cleaned;
	return cleaned[0 .. cleaned.toUTFindex(maxLen)] ~ "…";
}

/// Characters disallowed in a single-line task title: Unicode Cc (C0 and C1),
/// Zl (line separator), and Zp (paragraph separator).
bool isTitleControlChar(dchar c) pure nothrow @safe @nogc
{
	return c <= 0x1F || (c >= 0x7F && c <= 0x9F) || c == '\u2028' || c == '\u2029';
}

/// Normalize a title reported by a native agent for use as a task title.
/// Collapses each whitespace run (including line breaks, U+0085, U+2028,
/// U+2029) to one space and strips the ends. Returns null when the result is
/// empty, still contains a control character (Unicode Cc), or has 200 or
/// more code points — the limits a started task's title must satisfy.
string normalizeNativeTitle(string raw) pure @safe
{
	import std.array : appender;
	import std.uni : isWhite;
	import std.utf : byDchar;

	auto buf = appender!string;
	size_t count;
	bool pendingSpace;

	foreach (dchar c; raw.byDchar)
	{
		if (isWhite(c))
		{
			if (count > 0)
				pendingSpace = true;
			continue;
		}
		if (isTitleControlChar(c))
			return null;
		if (pendingSpace)
		{
			if (++count >= 200)
				return null;
			buf.put(' ');
			pendingSpace = false;
		}
		if (++count >= 200)
			return null;
		buf.put(c);
	}
	return count == 0 ? null : buf.data;
}

unittest
{
	assert(truncateTitle("short title", 20) == "short title");
}

unittest
{
	assert(truncateTitle("This title is too long", 10) == "This title…");
}

unittest
{
	assert(truncateTitle("", 10) == "");
}

unittest
{
	assert(truncateTitle("alpha\t\tbeta\n\ngamma", 100) == "alpha beta gamma");
}

unittest
{
	import std.array : join;
	import std.range : repeat;
	import std.utf : validate;

	auto prefix = "a".repeat(79).join;
	auto title = truncateTitle(prefix ~ "é…", 80);
	validate(title);
	assert(title == prefix ~ "é…");
	assert(truncateTitle("ééé", 2) == "éé…");
}

unittest
{
	import std.array : join;
	import std.range : repeat;

	assert(normalizeNativeTitle("  Fix\tthe\n widget  ") == "Fix the widget");
	assert(normalizeNativeTitle("a\u2028b") == "a b");
	assert(normalizeNativeTitle("a\u2029b\u0085c") == "a b c");
	assert(normalizeNativeTitle("") is null);
	assert(normalizeNativeTitle(" \n ") is null);
	assert(normalizeNativeTitle("bad\x1bcolor") is null);
	assert(normalizeNativeTitle("x\x7fy") is null);
	assert(normalizeNativeTitle("x\u0080y") is null);
	assert(normalizeNativeTitle("x\u009by") is null);

	auto accepted = "é".repeat(199).join;
	assert(normalizeNativeTitle(accepted) == accepted);
	assert(normalizeNativeTitle(" " ~ accepted ~ "\n") == accepted);
	assert(normalizeNativeTitle("é".repeat(200).join) is null);
}
