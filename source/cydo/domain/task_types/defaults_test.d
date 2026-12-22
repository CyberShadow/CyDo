/// Tests of the `task_type_defaults:` block.
module cydo.domain.task_types.defaults_test;

version (unittest):

import std.algorithm : canFind;
import std.exception : collectException;
import std.file : mkdirRecurse, readText, write;
import std.path : buildPath, dirName;
import std.typecons : tuple;

import configy.attributes : SetInfo;
import cydo.domain.task_types.catalog : TaskTypeCatalog;
import cydo.domain.task_types.definition;
import cydo.foundation.platform.features : Platform;
import cydo.foundation.testing : TestDir;
import cydo.runtime.config.yaml : ConfigFileException;

private struct Fixture
{
	string root;

	string file(string name) const { return buildPath(root, name); }

	void put(string name, string yaml) const
	{
		mkdirRecurse(file(name).dirName);
		write(file(name), yaml);
	}

	enum shipped = "defs/task-types.yaml";
	enum userPack = "config/packs/team/task-types.yaml";
	enum user = "config/task-types.yaml";
	static string project(string name) { return name ~ "/.cydo/task-types.yaml"; }

	TaskTypeCatalog catalog() const
	{
		put("defs/prompts/blank.md", "Blank prompt\n");
		return new TaskTypeCatalog(file("config"), file("defs"), file(shipped), (string name) => [name]);
	}
}

/// The values of a type that `task_type_defaults` can set.
private auto effective(TaskTypeCatalog catalog, string project, string type)
{
	auto error = catalog.loadError(project);
	assert(error is null, error);
	auto def = catalog.getTaskTypesForProject(project).byName(type);
	assert(def !is null, type);
	return tuple(def.status_file, def.memory, def.allow_wait_until);
}

@("Defaults merge across layers before each type's own value applies")
unittest
{
	auto scratch = TestDir("ttd");
	auto f = Fixture(scratch.path);
	f.put(f.shipped, q"END
task_types:
  plain: {}
  nothing:
  null_field: {status_file: ~, memory: ~, allow_wait_until: ~}
  own: {status_file: "no", memory: false, allow_wait_until: true}
  tuned: {}
  off: {enabled: false, memory: garbage}
  revived: {}
END");
	f.put(f.userPack, "task_type_defaults: {status_file: 'no', memory: true}\n");
	f.put(f.user, q"END
task_type_defaults:
  status_file: "yes"
  allow_wait_until: false
task_types:
  tuned: {memory: true}
  revived: {enabled: false}
END");
	auto a = f.file("a"), b = f.file("b"), c = f.file("c");
	f.put(f.project("a"), q"END
task_type_defaults: {memory: false}
task_types:
  plain: {memory: true}
  revived: {enabled: true}
  local: {}
END");
	f.put(f.project("b"), "task_types: {local: {}}\n");
	f.put(f.project("c"), "task_type_defaults:\ntask_types: {local: {}}\n");
	auto catalog = f.catalog;

	const off = SetInfo!bool(false, true), on = SetInfo!bool(true, true);
	// User file over user pack, field by field.
	const inherited = tuple("yes", true, off);
	void checkUserDefaults(string project)
	{
		foreach (type; ["blank", "plain", "nothing", "null_field"])
			assert(effective(catalog, project, type) == inherited, type);
		assert(effective(catalog, project, "own") == tuple("no", false, on));
		assert(effective(catalog, project, "tuned") == inherited);
		foreach (type; ["off", "revived"])
			assert(catalog.getTaskTypesForProject(project).byName(type) is null, type);
	}
	void checkProjectA()
	{
		// Project over user, field by field.
		foreach (type; ["blank", "nothing", "revived", "local"])
			assert(effective(catalog, a, type) == tuple("yes", false, off), type);
		// A type value beats any default, whichever layer each comes from.
		assert(effective(catalog, a, "plain") == tuple("yes", true, off));
		assert(effective(catalog, a, "tuned") == tuple("yes", true, off));
	}

	catalog.reloadGlobal();
	checkUserDefaults("");
	foreach (_; 0 .. 2)
	{
		catalog.reloadProject(a);
		checkProjectA();
		checkUserDefaults("");
		foreach (project; [b, c])
		{
			catalog.reloadProject(project);
			checkUserDefaults(project);
			assert(effective(catalog, project, "local") == inherited);
		}
	}
	auto first = catalog.getTaskTypesForProject(a);
	catalog.reloadProject(a);
	assert(catalog.getTaskTypesForProject(a) == first);
}

@("An absent or empty defaults block changes nothing")
unittest
{
	enum types = "task_types:\n  a: {memory: true}\n  b:\n  c: {enabled: false, memory: junk}\n";
	auto plain = composeTaskTypeLayers([TaskTypeLayerSource("a.yaml", types)]);
	foreach (block; ["", " {}", " ~", " {memory: ~}", " {status_file: ~, allow_wait_until: ~}"])
		assert(composeTaskTypeLayers([TaskTypeLayerSource("a.yaml", types ~ "task_type_defaults:" ~ block ~ "\n")])
			== plain, block);
}

@("Defaults reach every shipped type")
unittest
{
	auto config = composeTaskTypeLayers([
		TaskTypeLayerSource("shipped.yaml", readText(packagedTaskTypesPath())),
		TaskTypeLayerSource("overlay.yaml", "task_type_defaults: {allow_wait_until: false, status_file: 'no'}\n"),
	]);
	assert(config.types.length > 1);
	foreach (ref type; config.types)
		assert(type.allow_wait_until == SetInfo!bool(false, true) && type.status_file == "no", type.name);
}

@("A bad default is reported once where it was written")
unittest
{
	import std.array : replace;

	// The base has several types, so an error repeated per type would show.
	enum base = "task_types:\n  one: {}\n  two: {memory: true}\n  three: {}\n";
	enum withDefaults = base ~ "task_type_defaults: {memory: true, status_file: 'no'}\n";
	auto scratch = TestDir("ttd");
	auto f = Fixture(scratch.path);
	void check(string user, string expected, string shipped = base)
	{
		f.put(f.shipped, shipped);
		f.put(f.user, user);
		auto error = collectException!ConfigFileException(f.catalog.reloadGlobal());
		assert(error !is null, user);
		auto actual = error.msg.replace(scratch.path ~ "/", "");
		assert(actual == "defs/task-types.yaml, config/task-types.yaml: invalid: " ~ expected, actual);
	}
	static string block(string line) { return "# user file\ntask_type_defaults:\n  " ~ line ~ "\n"; }

	// Configy counts lines and columns from 0, atYamlNode counts lines from 1.
	enum file = "config/task-types.yaml", key = "task_type_defaults";
	enum validKeys = "Key is not a valid member of this section. There are 3 valid keys: "
		~ "allow_wait_until, status_file, memory";
	check(block("bogus: 1"), file ~ "(2:2): " ~ key ~ ".bogus: " ~ validKeys);
	check(block("model_class: small"), file ~ "(2:2): " ~ key ~ ".model_class: " ~ validKeys);
	check("# user file\ntask_type_defaults: []\n", file ~ "(1:20): " ~ key
		~ ": Expected to be a mapping (object), but is a sequence");
	foreach (shipped; [base, withDefaults])
	{
		check(block("memory: 5"), file ~ "(2:10): " ~ key
			~ ".memory: Expected a value tagged !!bool (boolean), but got !!int", shipped);
		check(block("memory: true\n  status_file: maybe"), file ~ ":4: " ~ key
			~ ": status_file must be yes or no, got 'maybe'", shipped);
	}

	static string type(string line) { return block("memory: true") ~ "task_types:\n  two:\n    " ~ line ~ "\n"; }
	check(type("memory: 5"), file
		~ "(5:12): task_types.two.memory: Expected a value tagged !!bool (boolean), but got !!int");
	check(type("status_file: maybe"), "task type 'two': status_file must be yes or no, got 'maybe'");
}

@("Windows reports a WaitUntil default at the block")
unittest
{
	auto error = collectException!ConfigFileException(composeTaskTypeLayers([TaskTypeLayerSource("a.yaml",
		"task_type_defaults: {allow_wait_until: true}\ntask_types: {a: {}, b: {}}\n")], Platform.windows));
	assert(error !is null && error.msg.canFind("task_type_defaults.allow_wait_until"), error is null ? "" : error.msg);
	assert(!error.msg.canFind("task_types["), error.msg);
}

@("Binding the expanded copy accepts everything the first bind accepts")
unittest
{
	// Every accepted spelling of a default against every accepted spelling of a type value.
	enum defaults = ["", "~", "{}", "{memory: ~}", "{\"status_file\": 'no'}",
		"{status_file: 'yes', memory: false, allow_wait_until: false}", "{allow_wait_until: ~, status_file: ~, memory: ~}",
		"{<<: {memory: true}}"];
	enum values = ["", "~", "{}", "{memory: }", "{\"memory\": true}", "{enabled: ~}", "{enabled: false}",
		"{enabled: false, memory: 3}", "{enabled: false, 5: x}", "{<<: {status_file: 'no'}}",
		"{memory: ~, status_file: 'no', allow_wait_until: true}",
		"{output_type: [report], creatable_tasks: {t: ~}, continuations: ~}", "!!null ''", "!!map {}"];
	size_t bound;
	foreach (d; defaults)
		foreach (v; values)
		{
			auto text = "task_types:\n  t: " ~ v ~ "\n  u: {}\n";
			auto before = collectException(composeTaskTypeLayers([TaskTypeLayerSource("a.yaml", text)]));
			auto after = collectException(composeTaskTypeLayers([
				TaskTypeLayerSource("a.yaml", text ~ "task_type_defaults: " ~ d ~ "\n")]));
			assert((before is null) == (after is null), d ~ " / " ~ v);
			bound += after is null;
		}
	assert(bound == defaults.length * (values.length - 1)); // One value is invalid by itself.
}
