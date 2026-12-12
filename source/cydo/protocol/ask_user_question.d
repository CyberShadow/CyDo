module cydo.protocol.ask_user_question;

import cydo.foundation.json : JSONFragment, jsonParse;
import cydo.foundation.json : SerializedObject;
import cydo.protocol : AskAnswerData, AskOptionData, AskQuestionData, AskString;
import std.algorithm : countUntil, startsWith;
import std.utf : byCodeUnit;
import std.typecons : Nullable, nullable;

enum AskTool : ubyte { none, native, cydo }

private alias Value = SerializedObject!(immutable(char));

AskTool askTool(string name, string server, string driver)
{
    if (name != "AskUserQuestion") return AskTool.none;
    if (server == "cydo") return AskTool.cydo;
    return !server.length && driver == "claude" ? AskTool.native : AskTool.none;
}

@("The shared ask identity table matches the index")
unittest
{
    static struct Case
    {
        string name, server, driver;
        AskTool expected;
    }
    foreach (test; jsonParse!(Case[])(import("ask-identity-vectors.json")))
        assert(askTool(test.name, test.server, test.driver) == test.expected);
}

private Value parseAskJson(const(char)[] text)
{
    try return jsonParse!Value(text);
    catch (Exception) return Value.init;
}

private Value field(Value object, string name)
{
    return object.type == Value.Type.object && name in object ? object[name] : Value.init;
}

private string asString(Value value)
{
    return value.type == Value.Type.string_ ? value.deserializeTo!string() : null;
}

private Nullable!AskString optionalString(Value value)
{
    return value.type == Value.Type.string_ ? nullable(AskString(asString(value))) : Nullable!AskString.init;
}

private Value extraFields(Value value, string[] consumed)
{
    foreach (key; consumed)
        value.remove(key);
    return value.length ? value : Value.init;
}

Nullable!(AskQuestionData[]) decodeAskQuestions(JSONFragment input)
{
    auto values = field(parseAskJson(input.json), "questions");
    if (values.type != Value.Type.array) return typeof(return).init;

    AskQuestionData[] questions;
    foreach (i; 0 .. values.length)
    {
        auto value = values[i];
        auto question = field(value, "question");
        auto options = field(value, "options");
        if (question.type != Value.Type.string_ || options.type != Value.Type.array)
            return typeof(return).init;

        AskOptionData[] decodedOptions;
        foreach (j; 0 .. options.length)
        {
            auto entry = options[j];
            auto label = field(entry, "label");
            if (label.type != Value.Type.string_) return typeof(return).init;
            auto description = optionalString(field(entry, "description"));
            decodedOptions ~= AskOptionData(AskString(asString(label)), description,
                extraFields(entry, description.isNull ? ["label"] : ["label", "description"]));
        }
        auto multi = field(value, "multiSelect");
        auto header = optionalString(field(value, "header"));
        auto multiSelect = multi.type == Value.Type.boolean
            ? nullable(multi.deserializeTo!bool()) : Nullable!bool.init;
        auto consumed = ["question", "options"];
        if (!header.isNull) consumed ~= "header";
        if (!multiSelect.isNull) consumed ~= "multiSelect";
        questions ~= AskQuestionData(AskString(asString(question)), header, decodedOptions, multiSelect,
            extraFields(value, consumed));
    }
    return nullable(questions);
}

private ptrdiff_t legacyValueEnd(string body, size_t start)
{
    foreach (i; start .. body.length)
        if (body[i] == '"' && (i + 1 == body.length || body[i + 1] == '.'))
            return i;
    return -1;
}

private string[string] legacyAnswers(const(AskQuestionData)[] questions, string body)
{
    string[string] answers;
    foreach (question; questions)
    {
        auto marker = "\"" ~ question.question.value ~ "\"=\"";
        auto start = countUntil(body.byCodeUnit, marker.byCodeUnit);
        if (start < 0) continue;
        auto valueStart = start + marker.length;
        auto end = legacyValueEnd(body, valueStart);
        if (end >= 0) answers[question.question.value] = body[valueStart .. end];
    }
    if (answers.length) return answers;

    size_t cursor;
    while (cursor < body.length)
    {
        auto quote = countUntil(body[cursor .. $].byCodeUnit, '"');
        if (quote < 0) break;
        auto start = cursor + quote + 1;
        auto sep = countUntil(body[start .. $].byCodeUnit, "\"=\"".byCodeUnit);
        if (sep < 0) break;
        auto keyEnd = start + sep;
        auto valueStart = keyEnd + 3;
        auto end = legacyValueEnd(body, valueStart);
        if (end < 0) break;
        answers[body[start .. keyEnd]] = body[valueStart .. end];
        cursor = end + 1;
        if (cursor < body.length && body[cursor] == '.') cursor++;
        if (cursor < body.length && body[cursor] == ' ') cursor++;
    }
    return answers;
}

private string resultText(Value content)
{
    if (content.type == Value.Type.string_) return asString(content);
    string text;
    if (content.type == Value.Type.array)
        foreach (i; 0 .. content.length)
        {
            auto block = content[i];
            auto type = field(block, "type");
            if (type.type != Value.Type.string_) return null;
            if (asString(type) != "text") continue;
            auto chunk = field(block, "text");
            if (chunk.type == Value.Type.none || chunk.type == Value.Type.null_) continue;
            if (chunk.type != Value.Type.string_) return null;
            text ~= asString(chunk);
        }
    return text;
}

Nullable!AskAnswerData[] decodeAskAnswers(AskTool tool, const(AskQuestionData)[] questions,
    JSONFragment content, JSONFragment toolResult, out Nullable!AskString comment)
{
    Nullable!AskAnswerData[] answers;
    if (tool == AskTool.native)
    {
        auto nativeAnswers = toolResult.json.length
            ? field(parseAskJson(toolResult.json), "answers") : Value.init;
        if (nativeAnswers.type != Value.Type.object) return answers;
        foreach (question; questions)
        {
            auto answer = field(nativeAnswers, question.question.value);
            answers ~= answer.type == Value.Type.string_
                ? nullable(AskAnswerData(joined: nullable(AskString(asString(answer))))) : Nullable!AskAnswerData.init;
        }
        return answers;
    }

    auto text = resultText(parseAskJson(content.json));
    enum prefix = "User has answered your questions: ";
    if (text.byCodeUnit.startsWith(prefix.byCodeUnit))
    {
        auto legacy = legacyAnswers(questions, text[prefix.length .. $]);
        foreach (question; questions)
        {
            auto joined = question.question.value in legacy;
            answers ~= joined ? nullable(AskAnswerData(joined: nullable(AskString(*joined)))) : Nullable!AskAnswerData.init;
        }
        return answers;
    }

    if (!text.length) return null;
    auto result = parseAskJson(text);
    auto values = field(result, "answers");
    auto note = field(result, "comment");
    if (asString(field(result, "type")) != "ask_user_question_answers"
        || values.type != Value.Type.array || values.length != questions.length
        || ("comment" in result && note.type != Value.Type.string_))
        return null;
    foreach (i; 0 .. values.length)
    {
        auto value = values[i];
        auto question = field(value, "question");
        auto options = field(value, "selectedOptions");
        auto custom = field(value, "customText");
        if (question.type != Value.Type.string_ || asString(question) != questions[i].question.value
            || options.type != Value.Type.array
            || ("customText" in value && custom.type != Value.Type.string_))
            return null;

        AskString[] selected;
        foreach (j; 0 .. options.length)
        {
            auto option = options[j];
            if (option.type != Value.Type.string_) return null;
            selected ~= AskString(asString(option));
        }
        answers ~= nullable(AskAnswerData(question: nullable(AskString(asString(question))),
            selectedOptions: nullable(selected), customText: optionalString(custom),
            extra: extraFields(value, ["question", "selectedOptions", "customText"])));
    }
    comment = optionalString(note);
    return answers;
}
