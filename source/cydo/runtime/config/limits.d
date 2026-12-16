module cydo.runtime.config.limits;

import configy.attributes : ConfigParser, Optional, SetInfo;
import cydo.runtime.config : CydoConfig;

struct MemorySize
{
	private enum Kind { bytes, percent, infinity }
	private Kind kind;
	private ulong amount;

	static MemorySize fromYAML(scope ConfigParser!MemorySize parser)
	{
		import std.exception : enforce;

		switch (parser.node.tag)
		{
			case "tag:yaml.org,2002:int":
				auto bytes = parser.parseAs!long;
				enforce(bytes >= 0 && cast(ulong) bytes <= maxFiniteBytes(),
					"Memory byte count is out of range");
				return MemorySize(Kind.bytes, cast(ulong) bytes);
			case "tag:yaml.org,2002:str":
				return fromString(parser.parseAs!string);
			default:
				throw new Exception("Expected a memory size string or integer byte count");
		}
	}

	static MemorySize fromString(string value)
	{
		import std.algorithm : all;
		import std.conv : to;
		import std.exception : enforce;

		if (value == "infinity")
			return MemorySize(Kind.infinity, 0);

		auto digits = value;
		ulong multiplier = 1;
		auto kind = Kind.bytes;
		if (digits.length)
		{
			switch (digits[$ - 1])
			{
				case 'K': multiplier = 1UL << 10; break;
				case 'M': multiplier = 1UL << 20; break;
				case 'G': multiplier = 1UL << 30; break;
				case 'T': multiplier = 1UL << 40; break;
				case '%': kind = Kind.percent; break;
				default: break;
			}
			if (multiplier != 1 || kind == Kind.percent)
				digits = digits[0 .. $ - 1];
		}

		auto diagnostic = "Invalid memory size: " ~ value;
		enforce(digits.length && digits.all!(c => c >= '0' && c <= '9'), diagnostic);
		auto amount = digits.to!ulong;
		auto limit = kind == Kind.percent ? 100 : maxFiniteBytes() / multiplier;
		enforce(amount <= limit, diagnostic);
		return MemorySize(kind, amount * multiplier);
	}

	private static ulong maxFiniteBytes()
	{
		version (linux)
		{
			import core.stdc.config : c_long;
			import core.sys.posix.unistd : sysconf, _SC_PAGESIZE;

			// Linux clamps memory limits at PAGE_COUNTER_MAX, where it reports "max".
			auto pageSize = sysconf(_SC_PAGESIZE);
			assert(pageSize > 0);
			static if (c_long.sizeof == 4)
				return cast(ulong) c_long.max * pageSize - 1;
			else
				return cast(ulong) (c_long.max / pageSize * pageSize) - 1;
		}
		else
			return ulong.max - 1;
	}

	string toDisplay() const
	{
		import std.conv : to;

		if (kind == Kind.bytes && amount > 0)
			foreach_reverse (i, suffix; "KMGT")
			{
				auto unit = 1UL << (10 * (i + 1));
				if (amount % unit == 0)
					return (amount / unit).to!string ~ suffix;
			}
		return toSystemd();
	}

	string toSystemd() const
	{
		import std.conv : to;

		final switch (kind)
		{
			case Kind.bytes: return amount.to!string;
			case Kind.percent: return amount.to!string ~ "%";
			case Kind.infinity: return "infinity";
		}
	}
}

struct MemoryLimitsConfig
{
	@Optional SetInfo!MemorySize max;
	@Optional SetInfo!MemorySize high;

	void validate(string path) const
	{
		import std.exception : enforce;

		if (max.set)
			enforce(max.value.kind == MemorySize.Kind.infinity || max.value.amount > 0,
				path ~ ".max must be greater than zero");
		if (high.set)
			enforce(high.value.kind == MemorySize.Kind.infinity || high.value.amount > 0,
				path ~ ".high must be greater than zero");
	}

	bool anySet() const
	{
		return max.set || high.set;
	}
}

struct SwapLimitsConfig
{
	@Optional SetInfo!MemorySize max;

	bool anySet() const
	{
		return max.set;
	}
}

struct ProcessCount
{
	private enum Kind { count, infinity }
	private Kind kind;
	private ulong amount;

	enum maxFiniteCount = 4_194_304UL;

	static ProcessCount count(ulong n) pure nothrow @nogc
	{
		assert(n >= 1 && n <= maxFiniteCount);
		return ProcessCount(Kind.count, n);
	}

	static ProcessCount fromYAML(scope ConfigParser!ProcessCount parser)
	{
		import std.exception : enforce;
		import std.format : format;

		switch (parser.node.tag)
		{
			case "tag:yaml.org,2002:int":
				auto n = parser.parseAs!long;
				enforce(n >= 1 && cast(ulong) n <= maxFiniteCount,
					format("Invalid process count: %d (use 1–4194304 or infinity)", n));
				return ProcessCount(Kind.count, cast(ulong) n);
			case "tag:yaml.org,2002:str":
				return fromString(parser.parseAs!string);
			default:
				throw new Exception("Expected a process count string or integer");
		}
	}

	static ProcessCount fromString(string value)
	{
		import std.algorithm : all;
		import std.conv : to;
		import std.exception : enforce;

		if (value == "infinity")
			return ProcessCount(Kind.infinity, 0);

		auto diagnostic = "Invalid process count: " ~ value ~ " (use 1–4194304 or infinity)";
		enforce(value.length && value.all!(c => c >= '0' && c <= '9'), diagnostic);
		auto amount = value.to!ulong;
		enforce(amount >= 1 && amount <= maxFiniteCount, diagnostic);
		return ProcessCount(Kind.count, amount);
	}

	string toSystemd() const
	{
		import std.conv : to;

		final switch (kind)
		{
			case Kind.count: return amount.to!string;
			case Kind.infinity: return "infinity";
		}
	}
}

struct ProcessLimitsConfig
{
	@Optional SetInfo!ProcessCount max;

	bool anySet() const
	{
		return max.set;
	}
}

struct CpuWeight
{
	private uint value_;

	enum minWeight = 1U;
	enum maxWeight = 10_000U;

	static CpuWeight weight(uint n) pure nothrow @nogc
	{
		assert(n >= minWeight && n <= maxWeight);
		return CpuWeight(n);
	}

	static CpuWeight fromYAML(scope ConfigParser!CpuWeight parser)
	{
		import std.exception : enforce;
		import std.format : format;

		switch (parser.node.tag)
		{
			case "tag:yaml.org,2002:int":
				auto n = parser.parseAs!long;
				enforce(n >= minWeight && n <= maxWeight,
					format("Invalid CPU weight: %d (use 1–10000)", n));
				return CpuWeight(cast(uint) n);
			case "tag:yaml.org,2002:str":
				return fromString(parser.parseAs!string);
			default:
				throw new Exception("Expected a CPU weight integer or digit string");
		}
	}

	static CpuWeight fromString(string value)
	{
		import std.algorithm : all;
		import std.conv : to;
		import std.exception : enforce;

		auto diagnostic = "Invalid CPU weight: " ~ value ~ " (use 1–10000)";
		enforce(value.length && value.all!(c => c >= '0' && c <= '9'), diagnostic);
		auto n = value.to!ulong;
		enforce(n >= minWeight && n <= maxWeight, diagnostic);
		return CpuWeight(cast(uint) n);
	}

	string toSystemd() const
	{
		import std.conv : to;

		return value_.to!string;
	}
}

struct CpuLimitsConfig
{
	@Optional SetInfo!CpuWeight weight;

	bool anySet() const
	{
		return weight.set;
	}
}

struct LimitsConfig
{
	@Optional MemoryLimitsConfig memory;
	@Optional SwapLimitsConfig swap;
	@Optional ProcessLimitsConfig processes;
	@Optional CpuLimitsConfig cpu;

	void validate(string path) const
	{
		memory.validate(path ~ ".memory");
	}

	bool anySet() const
	{
		return memory.anySet() || swap.anySet() || processes.anySet() || cpu.anySet();
	}
}

bool agentLimitsConfigured(const ref CydoConfig config)
{
	if (config.total_agent_limits.anySet() || config.sandbox.limits.anySet())
		return true;
	foreach (ref agent; config.agents)
		if (agent.sandbox.limits.anySet())
			return true;
	foreach (ref workspace; config.workspaces)
		if (workspace.sandbox.limits.anySet())
			return true;
	return false;
}

unittest // Each configuration layer can enable agent limits on its own.
{
	import cydo.runtime.config : AgentConfig, WorkspaceConfig;

	CydoConfig empty;
	assert(!agentLimitsConfigured(empty));
	auto limit = SetInfo!MemorySize(MemorySize.fromString("infinity"), true);

	CydoConfig total;
	total.total_agent_limits.memory.max = limit;
	assert(agentLimitsConfigured(total));

	CydoConfig globalSandbox;
	globalSandbox.sandbox.limits.memory.max = limit;
	assert(agentLimitsConfigured(globalSandbox));

	CydoConfig agent;
	agent.agents["claude"] = AgentConfig.init;
	agent.agents["claude"].sandbox.limits.memory.high = limit;
	assert(agentLimitsConfigured(agent));

	CydoConfig workspace;
	workspace.workspaces = [WorkspaceConfig.init];
	workspace.workspaces[0].sandbox.limits.swap.max = limit;
	assert(agentLimitsConfigured(workspace));

	auto procLimit = SetInfo!ProcessCount(ProcessCount.fromString("infinity"), true);

	CydoConfig totalProc;
	totalProc.total_agent_limits.processes.max = procLimit;
	assert(agentLimitsConfigured(totalProc));

	CydoConfig globalProc;
	globalProc.sandbox.limits.processes.max = procLimit;
	assert(agentLimitsConfigured(globalProc));

	CydoConfig agentProc;
	agentProc.agents["claude"] = AgentConfig.init;
	agentProc.agents["claude"].sandbox.limits.processes.max = procLimit;
	assert(agentLimitsConfigured(agentProc));

	CydoConfig workspaceProc;
	workspaceProc.workspaces = [WorkspaceConfig.init];
	workspaceProc.workspaces[0].sandbox.limits.processes.max = procLimit;
	assert(agentLimitsConfigured(workspaceProc));

	auto cpuLimit = SetInfo!CpuWeight(CpuWeight.weight(50), true);

	CydoConfig totalCpu;
	totalCpu.total_agent_limits.cpu.weight = cpuLimit;
	assert(agentLimitsConfigured(totalCpu));

	CydoConfig globalCpu;
	globalCpu.sandbox.limits.cpu.weight = cpuLimit;
	assert(agentLimitsConfigured(globalCpu));

	CydoConfig agentCpu;
	agentCpu.agents["claude"] = AgentConfig.init;
	agentCpu.agents["claude"].sandbox.limits.cpu.weight = cpuLimit;
	assert(agentLimitsConfigured(agentCpu));

	CydoConfig workspaceCpu;
	workspaceCpu.workspaces = [WorkspaceConfig.init];
	workspaceCpu.workspaces[0].sandbox.limits.cpu.weight = cpuLimit;
	assert(agentLimitsConfigured(workspaceCpu));
}

unittest // CPU weights accept 1–10000 and reject invalid inputs.
{
	import std.exception : assertThrown;

	foreach (input, expected; ["1": "1", "50": "50", "100": "100", "10000": "10000"])
		assert(CpuWeight.fromString(input).toSystemd() == expected, input);

	foreach (input; ["0", "10001", "-1", "+1", "0x10", "50%", "idle", "infinity", "1.5", "abc", ""])
		assertThrown(CpuWeight.fromString(input), "Accepted invalid CPU weight: " ~ input);
}

unittest // Process counts render in systemd's canonical form and reject invalid inputs.
{
	import std.exception : assertThrown;

	foreach (input, expected; [
		"1": "1", "8192": "8192", "4194304": "4194304", "infinity": "infinity",
	])
		assert(ProcessCount.fromString(input).toSystemd() == expected, input);

	foreach (input; ["0", "0%", "50%", "100%", "101%", "4194305", "-1", "+1", "0x10", "1.5%", "8K", "abc", ""])
		assertThrown(ProcessCount.fromString(input), "Accepted invalid process count: " ~ input);
}

unittest // Memory sizes render in systemd's canonical form.
{
	foreach (input, expected; [
		"8G": "8589934592", "512M": "536870912", "1024K": "1048576",
		"1T": "1099511627776", "1073741824": "1073741824", "0": "0",
		"0%": "0%", "50%": "50%", "infinity": "infinity",
	])
		assert(MemorySize.fromString(input).toSystemd() == expected, input);
}

unittest // Invalid units, syntax, percentages, and overflow are rejected.
{
	import std.exception : assertThrown;

	foreach (input; ["8GB", "8g", "1.5G", "-1", "150%", "+1", "0x10", "1e3", "abc", "", "99999999999999T",
		"18446744073709551615", "16777216T"])
		assertThrown(MemorySize.fromString(input), "Accepted invalid memory size: " ~ input);
}

version (linux) unittest // Numeric caps must stay below the kernel's unlimited value.
{
	import std.conv : to;
	import std.exception : assertThrown;

	auto largest = MemorySize.maxFiniteBytes();
	assert(MemorySize.fromString(largest.to!string).toSystemd() == largest.to!string);
	assertThrown(MemorySize.fromString((largest + 1).to!string));
	assertThrown(MemorySize.fromString("8388608T"));
}

@("Memory sizes display the largest exact binary unit")
unittest
{
	foreach (input, expected; [
		"2048": "2K", "3145728": "3M", "1024M": "1G", "2048G": "2T",
		"1536": "1536", "0": "0", "1536K": "1536K", "85%": "85%", "infinity": "infinity",
	])
		assert(MemorySize.fromString(input).toDisplay() == expected, input);
}
