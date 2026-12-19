module cydo.runtime.logging;

import cydo.foundation.platform.terminal : writeStderr;

import std.array : appender;
import std.conv : to;
import std.format : format;
import std.logger.core : LogLevel, Logger, sharedLog, systimeToISOString;
import std.string : lastIndexOf, representation;

/// Logger implementation that writes directly to stderr.
class RobustStderrLogger : Logger
{
	this(this This)(LogLevel lv = LogLevel.all)
	{
		super(lv);
	}

	override protected void writeLogMsg(ref LogEntry payload) @safe
	{
		auto line = formatLogLine(payload);
		writeStderr(cast(const(ubyte)[]) line.representation);
	}

	private string formatLogLine(ref LogEntry payload) @safe
	{
		auto ts = appender!string();
		systimeToISOString(ts, payload.timestamp);

		ptrdiff_t fnIdx = payload.file.lastIndexOf('/') + 1;
		ptrdiff_t funIdx = payload.funcName.lastIndexOf('.') + 1;
		return format("%s [%s] %s:%u:%s %s\n",
			ts.data,
			payload.logLevel.to!string,
			payload.file[fnIdx .. $],
			payload.line,
			payload.funcName[funIdx .. $],
			payload.msg);
	}
}

/// Install the robust stderr logger as sharedLog.
void installRobustLogger()
{
	auto oldLog = sharedLog;
	if (cast(RobustStderrLogger) cast() oldLog !is null)
		return;

	auto logger = new shared RobustStderrLogger();
	if (oldLog !is null)
		(cast() logger).logLevel = (cast() oldLog).logLevel;
	sharedLog = logger;
}
