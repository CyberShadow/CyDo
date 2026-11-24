module cydo.foundation.text.template_functions;

import std.exception : enforce;
import std.file : readText;
import std.format : format;
import std.path : expandTilde, isAbsolute;
import std.utf : UTFException;

import djinja.ast.node : TemplateNode;
import djinja.djinja : loadData;
import djinja.render : Render, registerFunction;

/// A prompt template, or a file it reads, is unusable as configured.
final class PromptConfigException : Exception
{
	this(string message, string file = __FILE__, size_t line = __LINE__)
	{
		super(message, file, line);
	}

	this(string message, Exception cause, string file = __FILE__, size_t line = __LINE__)
	{
		super(message, file, line, cause);
	}
}

TemplateNode loadTemplate(string text)
{
	return loadData(text);
}

void registerTemplateFunctions(Render renderer)
{
	renderer.registerFunction!readFileForTemplate("read_file");
}

private string readFileForTemplate(string path)
{
	auto expanded = expandTilde(path);
	enforce!PromptConfigException(expanded.isAbsolute, format(
		"read_file(\"%s\"): the path must be absolute or start with ~", path));
	try
		return readText(expanded);
	catch (UTFException e)
		throw new PromptConfigException(format!"Invalid UTF-8 in prompt file '%s': %s"(expanded, e.msg), e);
}
