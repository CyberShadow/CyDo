module cydo.agent.drivers.codex.base_instructions_test;

version (unittest):

import cydo.agent.drivers.codex.base_instructions : CodexModelCatalog, interactiveWaitSentence, patchAgenticBaseInstructions;

@("Codex agentic instructions replace each wait-limit sentence and preserve surrounding text")
unittest
{
	enum guidance = "Wait once.";
	enum before = "Heading\n\n- ";
	enum after = "\n- Next item\n";
	assert(patchAgenticBaseInstructions(before ~ interactiveWaitSentence ~ after, guidance)
		== before ~ guidance ~ after);
	assert(patchAgenticBaseInstructions(before ~ interactiveWaitSentence ~ after
		~ interactiveWaitSentence, guidance) == before ~ guidance ~ after ~ guidance);
}

@("Codex appends agentic guidance when stock instructions have no wait-limit sentence")
unittest
{
	assert(patchAgenticBaseInstructions("Stock instructions\n", "Wait once.")
		== "Stock instructions\n\n\nWait once.");
}

@("Codex model catalog patches absent or matching templates and skips incompatible entries")
unittest
{
	import cydo.foundation.json : toJson;
	import std.exception : assertThrown;

	enum stock = "- " ~ interactiveWaitSentence;
	enum expected = "- Wait once.";
	auto catalog = new CodexModelCatalog(`{"models":[`
		~ `{"slug":"missing-messages","base_instructions":` ~ toJson(stock) ~ `},`
		~ `{"slug":"null-messages","base_instructions":` ~ toJson(stock) ~ `,"model_messages":null},`
		~ `{"slug":"missing-template","base_instructions":` ~ toJson(stock) ~ `,"model_messages":{}},`
		~ `{"slug":"matching","base_instructions":` ~ toJson(stock)
			~ `,"model_messages":{"instructions_template":` ~ toJson(stock) ~ `}},`
		~ `{"slug":"different","base_instructions":` ~ toJson(stock)
			~ `,"model_messages":{"instructions_template":"Other instructions"}}]}`);
	foreach (slug; ["missing-messages", "null-messages", "missing-template", "matching"])
		assert(catalog.agenticBaseInstructions(slug, "Wait once.") == expected, slug);
	foreach (slug; ["unknown-model", "different"])
		assert(catalog.agenticBaseInstructions(slug, "Wait once.") is null, slug);
	assertThrown(new CodexModelCatalog(`{"models":[`));
}

@("The pinned Codex catalog still contains the stock wait-limit sentence")
unittest
{
	import cydo.foundation.json : jsonView;
	import cydo.foundation.testing : TestDir, externalTestsEnabled, requiredPin;
	import std.algorithm : canFind, count;
	import std.array : appender;
	import std.file : mkdir;
	import std.path : buildPath;
	import std.process : Config, Redirect, pipeProcess, wait;

	if (!externalTestsEnabled("pinned Codex base instructions catalog"))
		return;
	auto binary = requiredPin("CYDO_TEST_CODEX_BIN");
	auto scratch = TestDir("codex-model-catalog");
	auto home = buildPath(scratch.path, "home");
	auto codexHome = buildPath(scratch.path, "codex");
	mkdir(home);
	mkdir(codexHome);
	auto process = pipeProcess([binary, "debug", "models", "--bundled"], Redirect.stdout,
		["HOME": home, "CODEX_HOME": codexHome], Config.newEnv, scratch.path);
	auto output = appender!string;
	foreach (chunk; process.stdout.byChunk(4096))
		output.put(cast(const(char)[]) chunk);
	auto status = wait(process.pid);
	assert(status == 0, "Pinned Codex debug models failed");
	auto catalog = new CodexModelCatalog(output.data);
	auto models = jsonView(output.data)["models"];
	string listedDefault;
	long priority;
	foreach (model; models)
	{
		auto slug = model["slug"].get!string;
		if (model["visibility"].get!string == "list"
			&& (listedDefault is null || model["priority"].get!long < priority))
		{
			listedDefault = slug;
			priority = model["priority"].get!long;
		}
	}
	assert(listedDefault !is null, "The pinned Codex catalog has no listed default model");
	enum guidance = "Wait once for the command to finish.";
	foreach (slug; ["gpt-6.2-sol", listedDefault])
	{
		enum bumpHint = ": review the pinned Codex prompt and update interactiveWaitSentence if it changed";
		string stock;
		foreach (model; models)
			if (model["slug"].get!string == slug)
			{
				stock = model["base_instructions"].get!string;
				break;
			}
		assert(stock.count(interactiveWaitSentence) == 1, slug ~ bumpHint);
		auto patched = catalog.agenticBaseInstructions(slug, guidance);
		assert(patched.canFind(guidance), slug ~ ": expected an absent or matching instructions template");
		assert(!patched.canFind(interactiveWaitSentence), slug ~ bumpHint);
	}
}

version (linux)
{
	import ae.net.asockets : socketManager;
	import cydo.agent.drivers.codex.base_instructions : runCodexModelCatalog;
	import cydo.agent.process : DiagnosticTestLogger, InteractiveLaunch, ProcessSpec, SandboxInitLaunch;
	import std.logger.core : LogLevel, stdThreadLocalLog;

	@("Codex model catalog traces lifecycle and byte counts without tracing its payload")
	unittest
	{
		import std.algorithm : any, canFind, count, startsWith;
		import std.array : replicate;
		import std.format : format;

		enum markerHead = "catalog-payload-";
		enum markerTail = "trace-sentinel";
		enum marker = markerHead ~ markerTail;
		enum guidance = "Wait once.";
		enum head = `{"models":[{"slug":"fixture","base_instructions":"` ~ markerHead;
		enum tail = " " ~ interactiveWaitSentence ~ `"}]}`;
		enum paddingBytes = 256_000;
		enum stdoutBytes = head.length + markerTail.length + 1 + paddingBytes + tail.length;
		auto script = format(`printf '%%s%%s %%0%dd%%s' "$1" "$2" 0 "$3"`, paddingBytes);

		auto argv = ["sh", "-c", script, "test", head, markerTail, tail];
		foreach (variant, launch; [InteractiveLaunch(ProcessSpec(argv)),
			InteractiveLaunch(SandboxInitLaunch([], argv))])
		{
			auto previousLog = stdThreadLocalLog;
			scope (exit) stdThreadLocalLog = previousLog;
			auto log = new DiagnosticTestLogger(LogLevel.trace);
			stdThreadLocalLog = log;

			CodexModelCatalog catalog;
			runCodexModelCatalog(launch)
				.then((CodexModelCatalog result) { catalog = result; }, (Exception e) { assert(false, e.msg); })
				.ignoreResult();
			socketManager.loop();

			assert(catalog !is null);
			assert(catalog.agenticBaseInstructions("fixture", guidance)
				== marker ~ " " ~ "0".replicate(paddingBytes) ~ " " ~ guidance);
			assert(!log.messages.any!(msg => msg.canFind(marker) || msg.startsWith("[codex-models] <")),
				variant == 0 ? "Direct catalog traced its payload" : "Wrapped catalog traced its payload");
			assert(log.messages.any!(msg => msg.startsWith("agent process spawned: codex-models pid ")));
			assert(log.messages.any!(msg => msg.startsWith("agent process exited: codex-models (")));
			assert(log.messages.count!(msg => msg.startsWith("codex debug models exit:")) == 1);
			assert(log.messages.canFind(format("codex debug models exit: status=0 stdout=%d bytes stderr=0 bytes",
				stdoutBytes)));
		}
	}

	@("Codex model catalog parse failure warns with only the first 256 bytes")
	unittest
	{
		import std.algorithm : all, canFind;
		import std.array : replicate;
		import std.exception : collectException;
		import std.format : format;
		import std.string : replace;

		enum head = "{\"models\":t\ninvalid-catalog-head ";
		enum tail = " invalid-catalog-tail";
		auto padding = "x".replicate(255 - head.length);
		auto payload = head ~ padding ~ "\xC3\xA9" ~ "x".replicate(256) ~ tail;
		auto parseError = collectException(new CodexModelCatalog(payload));
		assert(parseError !is null && parseError.msg.canFind('\n'));

		auto previousLog = stdThreadLocalLog;
		scope (exit) stdThreadLocalLog = previousLog;
		auto log = new DiagnosticTestLogger(LogLevel.warning);
		stdThreadLocalLog = log;

		Exception rejection;
		runCodexModelCatalog(InteractiveLaunch(SandboxInitLaunch([], ["sh", "-c", `printf '%s' "$1"`, "test", payload])))
			.then((CodexModelCatalog) { assert(false, "Invalid catalog fulfilled"); },
				(Exception e) { rejection = e; }).ignoreResult();
		socketManager.loop();

		assert(rejection !is null && rejection.msg == parseError.msg);
		auto expectedWarning = format("codex debug models output did not parse (%d bytes): %s; output starts: %s",
			payload.length, parseError.msg.replace("\n", `\x0A`), head.replace("\n", `\x0A`) ~ padding ~ `\xC3`);
		assert(log.messages == [expectedWarning]);
		assert((cast(const(ubyte)[]) log.messages[0]).all!(b => b >= 0x20 && b <= 0x7E));
	}

	@("Codex model catalog rejects with status and stderr on non-zero exit")
	unittest
	{
		Exception rejection;
		runCodexModelCatalog(InteractiveLaunch(SandboxInitLaunch([], ["sh", "-c", "echo catalog-error >&2; exit 3"])))
			.then((CodexModelCatalog) { assert(false, "Failed catalog command fulfilled"); },
				(Exception e) { rejection = e; }).ignoreResult();
		socketManager.loop();

		assert(rejection !is null && rejection.msg == "codex debug models exited with status 3: catalog-error");
	}
}
