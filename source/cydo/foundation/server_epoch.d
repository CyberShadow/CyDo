module cydo.foundation.server_epoch;

string serverEpoch()
{
	static __gshared string epoch;
	synchronized
	{
		if (epoch is null)
		{
			import std.format : format;
			import std.stdio : File;

			ubyte[16] bytes;
			auto random = File("/dev/urandom", "rb");
			auto result = random.rawRead(bytes[]);
			assert(result.length == bytes.length, "Could not read the server epoch");
			epoch = format!"%(%02x%)"(result);
		}
		return epoch;
	}
}
