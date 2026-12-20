module cydo.domain.task_types.status_file;

enum string defaultStatusFileExpr = `{{ "yes" if singleton else "no" }}`;

bool evaluateStatusFile(string expression, string source, string taskType,
	bool interactive, bool singleton)
{
	import cydo.foundation.text.template_functions : createTemplateRenderer, loadTemplate, TemplateHelpers;
	import std.algorithm : canFind;
	import std.string : strip;
	import uninode.node : UniNode;

	if (expression.canFind("{{"))
	{
		auto context = [
			"task_type": UniNode(taskType),
			"interactive": UniNode(interactive),
			"singleton": UniNode(singleton),
		];
		try
			expression = createTemplateRenderer(loadTemplate(expression), TemplateHelpers.common).render(UniNode(context));
		catch (Exception e)
			throw new Exception(source ~ ": status_file: " ~ e.msg, e);
	}
	switch (expression.strip)
	{
		case "yes": return true;
		case "no": return false;
		default:
			throw new Exception(source ~ ": status_file must be yes or no, got '" ~ expression ~ "'");
	}
}

unittest // The default enables status guidance for singletons across both interactive values.
{
	foreach (interactive; [false, true])
	{
		assert(evaluateStatusFile(defaultStatusFileExpr, "test source", "sample", interactive, true));
		assert(!evaluateStatusFile(defaultStatusFileExpr, "test source", "sample", interactive, false));
	}
}

unittest // Literal settings override the singleton default.
{
	assert(evaluateStatusFile("yes", "test source", "sample", false, false));
	assert(!evaluateStatusFile("no", "test source", "sample", false, true));
}

unittest // A template that renders an invalid value identifies its source.
{
	import std.algorithm : canFind;
	import std.exception : collectException;

	auto error = collectException(evaluateStatusFile(`{{ "maybe" }}`, "test source", "sample", false, false));
	assert(error !is null);
	assert(error.msg.canFind("test source") && error.msg.canFind("got 'maybe'"), error.msg);
}
