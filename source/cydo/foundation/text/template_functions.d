module cydo.foundation.text.template_functions;

import std.exception : enforce;
import std.file : readText;
import std.format : format;
import std.path : expandTilde, isAbsolute;

import djinja.ast.node : TemplateNode;
import djinja.djinja : loadData;
import djinja.render : Render, registerFunction;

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
	enforce(expanded.isAbsolute, format(
		"read_file(\"%s\"): the path must be absolute or start with ~", path));
	return readText(expanded);
}
