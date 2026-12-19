module cydo.workflow.tasks.suggestions;

import cydo.foundation.json : jsonParse;

import cydo.domain.task_types.definition : substituteVars;
import cydo.workflow.history.abbrev : buildSuggestionContext, SuggestionContext;

package(cydo) enum suggestionTemplatePath = "prompts/generate-suggestions.md";
package(cydo) enum suggestionModelClass = "small";

package(cydo) struct SuggestionPrompt
{
	string history;
	string prompt;
	string[] inlineSuggestions;
}

package(cydo) SuggestionPrompt buildSuggestionPrompt(string[] envelopes,
	lazy string templateText, string sourcePath = null, int parentTid = 0)
{
	import std.exception : enforce;
	import std.logger : warningf;
	import std.utf : UTFException;

	SuggestionContext context;
	try
		context = buildSuggestionContext(envelopes, sourcePath, parentTid);
	catch (UTFException e)
	{
		warningf("generateSuggestions: invalid history text: %s", e.msg);
		return SuggestionPrompt.init;
	}
	if (!context.conversation.length)
		return SuggestionPrompt.init;
	auto source = templateText;
	enforce(source !is null, "Prompt file not found: " ~ suggestionTemplatePath);
	return SuggestionPrompt(context.conversation, substituteVars(source,
		["conversation": context.conversation, "last_message": context.lastMessage]), context.inlineSuggestions);
}

package(cydo) string[] parseSuggestionOutput(string result)
{
	return jsonParse!(string[])(result);
}

@("Shipped suggestion template places the final reply after the conversation")
unittest
{
	import std.algorithm : canFind, count, startsWith;
	import std.file : readText;
	import std.string : indexOf;
	import cydo.foundation.testing : repositoryTestPath;

	enum body = "The distinctive relay is ready.\nUse terminal seven.";
	auto history = [
		`{"event":{"type":"item/started","item_type":"user_message","text":"Check the relay"}}`,
		`{"event":{"type":"item/started","item_type":"tool_use","name":"Bash"}}`,
		`{"event":{"type":"turn/result","result":"The distinctive relay is ready.\nUse terminal seven."}}`,
	];
	auto production = readText(repositoryTestPath("defs/" ~ suggestionTemplatePath));
	auto prompt = buildSuggestionPrompt(history, production);
	assert(prompt.prompt.startsWith("[SUGGESTION MODE:") && prompt.history.startsWith("[Session:"));
	assert(!prompt.history.canFind(body) && prompt.prompt.count(body) == 1, prompt.prompt);
	auto contextIndex = prompt.prompt.indexOf(prompt.history);
	auto headingIndex = prompt.prompt.indexOf("Final assistant message:\n");
	assert(contextIndex >= 0 && headingIndex > contextIndex && prompt.prompt.indexOf(body) > headingIndex);
}

@("Suggestion prompts strip assistant tags and collect options from the final reply")
unittest
{
	import std.algorithm : canFind;

	auto history = [
		`{"event":{"type":"item/started","item_type":"user_message","text":"Quote <suggestion>user example</suggestion>."}}`,
		`{"event":{"type":"turn/result","result":"Earlier: <suggestion>inspect logs</suggestion>."}}`,
		`{"event":{"type":"item/started","item_type":"user_message","text":"What comes next?"}}`,
		`{"event":{"type":"turn/result","result":"Now <suggestion>run tests</suggestion> or <suggestion>review results</suggestion>."}}`,
	];
	auto built = buildSuggestionPrompt(history, "{{conversation}}\nFinal assistant message:\n{{last_message}}");
	assert(built.history.canFind("USER: Quote <suggestion>user example</suggestion>."), built.history);
	assert(built.history.canFind("A: Earlier: inspect logs."), built.history);
	assert(built.prompt.canFind("A: Earlier: inspect logs."), built.prompt);
	assert(built.prompt.canFind("Final assistant message:\nNow run tests or review results."), built.prompt);
	assert(!built.prompt.canFind("<suggestion>inspect logs", "<suggestion>run tests", "<suggestion>review results"), built.prompt);
	assert(built.inlineSuggestions == ["run tests", "review results"]);
}
