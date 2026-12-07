module cydo.workflow.tasks.suggestions;

import ae.utils.json : jsonParse;

import cydo.domain.task_types.definition : substituteVars;
import cydo.workflow.history.abbrev : buildAbbreviatedHistoryFromStrings;

package(cydo) enum suggestionTemplatePath = "prompts/generate-suggestions.md";
package(cydo) enum suggestionModelClass = "small";

package(cydo) struct SuggestionPrompt
{
	string history;
	string prompt;
}

package(cydo) SuggestionPrompt buildSuggestionPrompt(string[] envelopes,
	lazy string templateText, string sourcePath = null)
{
	import std.exception : enforce;
	import std.logger : warningf;
	import std.utf : UTFException;

	string history;
	try
		history = buildAbbreviatedHistoryFromStrings(envelopes, sourcePath);
	catch (UTFException e)
	{
		warningf("generateSuggestions: invalid history text: %s", e.msg);
		return SuggestionPrompt.init;
	}
	if (!history.length)
		return SuggestionPrompt.init;
	auto source = templateText;
	enforce(source !is null, "Prompt file not found: " ~ suggestionTemplatePath);
	return SuggestionPrompt(history, substituteVars(source, ["conversation": history]));
}

package(cydo) string[] parseSuggestionOutput(string result)
{
	return jsonParse!(string[])(result);
}
