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
