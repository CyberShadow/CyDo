module cydo.foundation.text.template_functions;

import std.exception : enforce;
import std.file : readText;
import std.format : format;
import std.path : expandTilde, isAbsolute;
import std.string : strip;

import djinja.render : Render, registerFunction;

void registerTemplateFunctions(Render renderer)
{
	renderer.registerFunction!readFileForTemplate("read_file");
	renderer.registerFunction!trim("trim");
}

private string readFileForTemplate(string path)
{
	auto expanded = expandTilde(path);
	enforce(expanded.isAbsolute, format(
		"read_file(\"%s\"): the path must be absolute or start with ~", path));
	return readText(expanded);
}

private string trim(string value)
{
	return value.strip;
}
