module cydo.agent.elicitation_test;

version (unittest):

import std.algorithm : map;
import std.array : array;
import std.exception : assertThrown, collectException;
import std.range : empty;

import cydo.agent.elicitation : checkedElicitationUrl, ElicitationUnsupported, mcpElicitResult,
	parseMcpForm;
import cydo.agent.session : AgentDialogOutcome;
import cydo.foundation.json : JSONFragment, ownJson;
import cydo.protocol : AgentDialogResult, AgentFormField, AgentFormFieldType, AgentFormOption;

private AgentFormField[] parseProperty(string property)
{
	return parseMcpForm(JSONFragment(`{"type":"object","properties":{"f":` ~ property ~ `}}`), ["f"]);
}

private AgentFormField parseOne(string property)
{
	auto fields = parseProperty(property);
	assert(fields.length == 1);
	return fields[0];
}

@("An MCP form keeps the given field order, labels and required flags")
unittest
{
	auto fields = parseMcpForm(JSONFragment(`{"type":"object","title":"Form","properties":{`
		~ `"a":{"type":"string","title":"First","description":"About"},"b":{"type":"boolean"}},`
		~ `"required":["a","ghost"]}`), ["b", "a"]);
	assert(fields.map!(field => field.key).array == ["b", "a"]);
	assert(fields[0].label == "b" && !fields[0].required);
	assert(fields[1].label == "First" && fields[1].description == "About" && fields[1].required);
	assert(fields[0].type == AgentFormFieldType.boolean && fields[1].type == AgentFormFieldType.text);
}

@("An MCP form without properties has no fields")
unittest
{
	assert(parseMcpForm(JSONFragment(`{"type":"object","properties":{}}`), []).empty);
}

@("MCP string, number and list limits are kept, fractional ones included")
unittest
{
	auto text = parseOne(`{"type":"string","format":"email","minLength":1.5,"maxLength":9}`);
	assert(text.format == "email" && text.min_length.get == 1.5 && text.max_length.get == 9);
	auto number = parseOne(`{"type":"number","minimum":-0.5,"maximum":2}`);
	assert(number.type == AgentFormFieldType.number);
	assert(number.minimum.get == -0.5 && number.maximum.get == 2);
	assert(parseOne(`{"type":"integer"}`).type == AgentFormFieldType.integer);
	auto list = parseOne(`{"type":"array","minItems":1,"maxItems":2,"items":{"enum":["a"]}}`);
	assert(list.type == AgentFormFieldType.choices);
	assert(list.min_items.get == 1 && list.max_items.get == 2);
}

@("MCP options are labelled by their titles and fall back to the value per entry")
unittest
{
	auto named = parseOne(`{"type":"string","enum":["a","b"],"enumNames":["A"]}`);
	assert(named.type == AgentFormFieldType.choice);
	assert(named.options == [AgentFormOption("a", "A"), AgentFormOption("b", "b")]);
	auto extra = parseOne(`{"type":"string","enum":["a"],"enumNames":["A","B"]}`);
	assert(extra.options == [AgentFormOption("a", "A")]);
	auto blank = parseOne(`{"type":"string","enum":["a",""],"enumNames":["",""]}`);
	assert(blank.options == [AgentFormOption("a", "a"), AgentFormOption("", "")]);
	auto untitled = parseOne(`{"type":"string","oneOf":[{"const":"a","title":""}]}`);
	assert(untitled.options == [AgentFormOption("a", "a")]);
	auto oneOf = parseOne(`{"type":"string","oneOf":[{"const":"a","title":"A"},{"const":"b"}]}`);
	assert(oneOf.options == [AgentFormOption("a", "A"), AgentFormOption("b", "b")]);
	auto anyOf = parseOne(`{"type":"array","items":{"anyOf":[{"const":"a","title":"A"}]}}`);
	assert(anyOf.options == [AgentFormOption("a", "A")]);
}

@("MCP defaults are kept in the field's answer type")
unittest
{
	assert(parseOne(`{"type":"string","default":"x\ny"}`).default_.json == `"x\ny"`);
	assert(parseOne(`{"type":"number","default":-1.5}`).default_.json == `-1.5`);
	assert(parseOne(`{"type":"integer","default":3}`).default_.json == `3`);
	assert(parseOne(`{"type":"boolean","default":false}`).default_.json == `false`);
	assert(parseOne(`{"type":"string","enum":["a"],"default":"a"}`).default_.json == `"a"`);
	assert(parseOne(`{"type":"array","items":{"enum":["a","b"]},"default":["b"]}`).default_.json
		== `["b"]`);
}

@("A choice default outside the options is dropped")
unittest
{
	assert(!parseOne(`{"type":"string","enum":["a"],"default":"z"}`).default_.json.length);
	assert(!parseOne(`{"type":"array","items":{"enum":["a"]},"default":["a","z"]}`)
		.default_.json.length);
}

@("Unsupported or malformed MCP form schemas are rejected")
unittest
{
	foreach (property; [
		`{"type":"object","properties":{}}`,
		`{}`,
		`{"type":"null"}`,
		`{"$ref":"#/defs/x"}`,
		`{"type":["string","null"]}`,
		`{"type":"array"}`,
		`{"type":"string","enum":[]}`,
		`{"type":"string","oneOf":[]}`,
		`{"type":"array","items":{"enum":[]}}`,
		`{"type":"array","items":{"anyOf":[]}}`,
		`{"type":"array","items":{"type":"object","properties":{}}}`,
		`{"type":"array","items":{"type":"string"}}`,
		`{"type":"string","format":"password"}`,
		`{"type":"string","default":1}`,
		`{"type":"number","default":"1"}`,
		`{"type":"integer","default":1.5}`,
		`{"type":"boolean","default":"true"}`,
		`{"type":"string","enum":["a"],"default":1}`,
		`{"type":"array","items":{"enum":["a"]},"default":"a"}`,
		`{"type":"array","items":{"enum":["a"]},"default":[1]}`,
		`{"oneOf":[{"const":"a","title":"A"}]}`,
		`{"type":"string","enum":[1]}`,
		`{"type":"string","oneOf":[{"title":"A"}]}`,
	])
		assert(collectException!ElicitationUnsupported(parseProperty(property)) !is null, property);

	foreach (schema; [
		``,
		`[]`,
		`{"type":"array","properties":{}}`,
		`{"type":"object"}`,
		`{"properties":{}}`,
	])
		assert(collectException!ElicitationUnsupported(parseMcpForm(JSONFragment(schema), [])) !is null,
			schema);
}

@("An MCP form's field order must name exactly its properties")
unittest
{
	auto schema = JSONFragment(`{"type":"object","properties":{"a":{"type":"string"}}}`);
	assertThrown!ElicitationUnsupported(parseMcpForm(schema, []));
	assertThrown!ElicitationUnsupported(parseMcpForm(schema, ["b"]));
	assertThrown!ElicitationUnsupported(parseMcpForm(schema, ["a", "a"]));
}

@("Only http and https links with a host are accepted")
unittest
{
	foreach (url; [
		"http://example.com",
		"https://example.com/a?b=c#d",
		"HTTPS://Example.com",
		"https://user:pw@example.com:8080/x",
		"https://[::1]:80/",
		"https://bank.com@evil.example",
	])
		assert(checkedElicitationUrl(url) == url);

	foreach (url; [
		"",
		"javascript:alert(1)",
		"file:///etc/passwd",
		"data:text/html,x",
		"ftp://example.com",
		"//example.com",
		"https:/example.com",
		"https://",
		"https:///path",
		"https://?q",
		"https://:80",
		"https://user@",
		"https://example.com/\n",
		"https://exa\tmple.com",
		"https://example.com/\x1b[0m",
	])
		assert(collectException!ElicitationUnsupported(checkedElicitationUrl(url)) !is null, url);
}

@("Each answer to an elicitation maps to an MCP ElicitResult")
unittest
{
	auto content = ownJson(JSONFragment(`{"a":["b"],"n":1}`));
	assert(mcpElicitResult(AgentDialogOutcome(AgentDialogResult.submitted, null, content))
		== `{"action":"accept","content":{"a":["b"],"n":1}}`);
	assert(mcpElicitResult(AgentDialogOutcome(AgentDialogResult.confirmed)) == `{"action":"accept"}`);
	assert(mcpElicitResult(AgentDialogOutcome(AgentDialogResult.declined)) == `{"action":"decline"}`);
	assert(mcpElicitResult(AgentDialogOutcome(AgentDialogResult.cancelled)) == `{"action":"cancel"}`);
}
