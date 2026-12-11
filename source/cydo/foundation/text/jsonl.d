module cydo.foundation.text.jsonl;

package(cydo) class HistoryDataError : Exception
{
	size_t line;

	this(string message, size_t line = 0)
	{
		this.line = line;
		super(message);
	}
}

package(cydo) class JsonlRowError : HistoryDataError
{
	this(string path, size_t line, Exception cause)
	{
		import std.format : format;

		super(format!"%s:%d: %s"(path, line, cause.msg), line);
	}
}

/// Iterate physical JSONL rows without interpreting bytes inside each record.
auto jsonlRows(string content)
{
	import std.algorithm.searching : find;
	import std.string : representation;

	static struct Rows
	{
		private string remaining;
		private size_t lf;

		this(string content)
		{
			remaining = content;
			locateLf();
		}

		private void locateLf()
		{
			lf = remaining.length - remaining.representation.find(cast(ubyte) '\n').length;
		}

		@property bool empty() const { return remaining.length == 0; }

		@property string front() const
		{
			assert(!empty);
			size_t end = lf;
			if (end < remaining.length && end > 0 && remaining[end - 1] == '\r')
				end--;
			return remaining[0 .. end];
		}

		void popFront()
		{
			assert(!empty);
			remaining = remaining[lf + (lf < remaining.length) .. $];
			locateLf();
		}
	}

	return Rows(content);
}

package(cydo) C[] completeJsonlPrefix(C)(C[] content)
{
	import std.string : lastIndexOf;
	return content[0 .. content.lastIndexOf('\n') + 1];
}

package(cydo) string readCompleteJsonl(string path)
{
	string tail;
	return readCompleteJsonl(path, tail);
}

package(cydo) string readCompleteJsonl(string path, out string tail)
{
	import std.file : read;
	import std.utf : validate;

	auto content = cast(string) read(path);
	auto prefix = completeJsonlPrefix(content);
	validate(prefix);
	tail = content[prefix.length .. $];
	return prefix;
}

unittest
{
	import std.array : array;
	import std.json : parseJSON;

	assert(jsonlRows("").empty);
	assert(jsonlRows("\n").array == [""]);
	assert(jsonlRows("a\r\n\n\r\nb\rc\nlast\r").array == ["a", "", "", "b\rc", "last\r"]);
	assert(jsonlRows("a\n").array == ["a"]);

	enum payload = "before\u2028\u2029\u0085after";
	enum row = `{"content":"` ~ payload ~ `"}`;
	assert(jsonlRows(row ~ "\n").array == [row]);
	assert(parseJSON(jsonlRows(row).front)["content"].str == payload);
}

/// Row identity assumes that SHA-256 does not collide.
struct JsonlRowDigest
{
	ubyte[32] bytes;
}

/// Hash a framed JSONL row, with the CR before LF already stripped.
JsonlRowDigest jsonlRowDigest(const(char)[] row)
{
	import std.digest.sha : sha256Of;

	return JsonlRowDigest(sha256Of(row));
}
