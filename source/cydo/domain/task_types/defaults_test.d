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
	return tuple(def.status_file, def.memory, def.allow_wait_until, def.disk_cleanup);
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
  null_field: {disk_cleanup: ~, status_file: ~, memory: ~, allow_wait_until: ~}
  null_leaf: {disk_cleanup: {threshold_bytes: ~}}
  own: {disk_cleanup: {on_exit: true}, status_file: "no", memory: false, allow_wait_until: true}
  tuned: {}
  off: {enabled: false, disk_cleanup: garbage}
  revived: {}
END");
	f.put(f.userPack, "task_type_defaults: {disk_cleanup: {threshold_bytes: 3}, status_file: 'no', memory: true}\n");
	f.put(f.user, q"END
task_type_defaults:
  disk_cleanup: {on_exit: false, threshold_bytes: 5}
  status_file: "yes"
  allow_wait_until: false
task_types:
  tuned: {memory: true, disk_cleanup: {threshold_bytes: 50}}
  revived: {enabled: false}
END");
	auto a = f.file("a"), b = f.file("b"), c = f.file("c");
	f.put(f.project("a"), q"END
task_type_defaults: {disk_cleanup: {threshold_bytes: 7}, memory: false}
task_types:
  plain: {memory: true, disk_cleanup: {on_exit: true}}
  revived: {enabled: true}
  local: {}
END");
	f.put(f.project("b"), "task_types: {local: {}}\n");
	f.put(f.project("c"), "task_type_defaults:\ntask_types: {local: {}}\n");
	auto catalog = f.catalog;

	const off = SetInfo!bool(false, true), on = SetInfo!bool(true, true);
	// User file over user pack, field by field.
	const inherited = tuple("yes", true, off, DiskCleanupConfig(false, 5));
	void checkUserDefaults(string project)
	{
		foreach (type; ["blank", "plain", "nothing", "null_field", "null_leaf"])
			assert(effective(catalog, project, type) == inherited, type);
		assert(effective(catalog, project, "own") == tuple("no", false, on, DiskCleanupConfig(true, 5)));
		assert(effective(catalog, project, "tuned") == tuple("yes", true, off, DiskCleanupConfig(false, 50)));
		foreach (type; ["off", "revived"])
			assert(catalog.getTaskTypesForProject(project).byName(type) is null, type);
	}
	void checkProjectA()
	{
		// Project over user, field by field.
		foreach (type; ["blank", "nothing", "revived", "local"])
			assert(effective(catalog, a, type) == tuple("yes", false, off, DiskCleanupConfig(false, 7)), type);
		// A type value beats any default, whichever layer each comes from.
		assert(effective(catalog, a, "plain") == tuple("yes", true, off, DiskCleanupConfig(true, 7)));
		assert(effective(catalog, a, "tuned") == tuple("yes", true, off, DiskCleanupConfig(false, 50)));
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
	enum types = "task_types:\n  a: {disk_cleanup: {threshold_bytes: 9}}\n  b:\n  c: {enabled: false, disk_cleanup: junk}\n";
	auto plain = composeTaskTypeLayers([TaskTypeLayerSource("a.yaml", types)]);
	assert(plain.defaults == TaskTypeDefaults.init);
	foreach (block; ["", " {}", " ~", " {disk_cleanup: }", " {disk_cleanup: {}, status_file: ~}",
		" {memory: ~, allow_wait_until: ~}"])
		assert(composeTaskTypeLayers([TaskTypeLayerSource("a.yaml", types ~ "task_type_defaults:" ~ block ~ "\n")])
			== plain, block);
}

@("Defaults reach every shipped type")
unittest
{
	auto config = composeTaskTypeLayers([
		TaskTypeLayerSource("shipped.yaml", readText(packagedTaskTypesPath())),
		TaskTypeLayerSource("overlay.yaml", "task_type_defaults: {disk_cleanup: {on_exit: false}, allow_wait_until: false, "
			~ "status_file: 'no'}\n"),
	]);
	assert(config.types.length > 1);
	foreach (ref type; config.types)
		assert(!type.disk_cleanup.on_exit && type.allow_wait_until == SetInfo!bool(false, true)
			&& type.status_file == "no", type.name);
}

@("A bad default is reported once where it was written")
unittest
{
	import std.array : replace;

	// The base has several types, so an error repeated per type would show.
	enum base = "task_types:\n  one: {}\n  two: {disk_cleanup: {on_exit: true}}\n  three: {}\n";
	enum withDefaults = base ~ "task_type_defaults: {memory: true, disk_cleanup: {on_exit: false}}\n";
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
	static string nested(string line) { return block("disk_cleanup:\n    " ~ line); }

	// Configy counts lines and columns from 0, atYamlNode counts lines from 1.
	enum file = "config/task-types.yaml", key = "task_type_defaults";
	enum validKeys = "Key is not a valid member of this section. There are 4 valid keys: "
		~ "disk_cleanup, allow_wait_until, status_file, memory";
	check(block("bogus: 1"), file ~ "(2:2): " ~ key ~ ".bogus: " ~ validKeys);
	check(block("model_class: small"), file ~ "(2:2): " ~ key ~ ".model_class: " ~ validKeys);
	check(nested("bogus: 1"), file ~ "(3:4): " ~ key ~ ".disk_cleanup.bogus: Key is not a valid member of this "
		~ "section. There are 2 valid keys: on_exit, threshold_bytes");
	check(block("disk_cleanup: false"), file ~ "(2:16): " ~ key
		~ ".disk_cleanup: Expected to be a mapping (object), but is a scalar");
	check("# user file\ntask_type_defaults: []\n", file ~ "(1:20): " ~ key
		~ ": Expected to be a mapping (object), but is a sequence");
	enum badThreshold = ".disk_cleanup.threshold_bytes: must be positive";
	foreach (shipped; [base, withDefaults])
	{
		check(nested("on_exit: 5"), file ~ "(3:13): " ~ key
			~ ".disk_cleanup.on_exit: Expected a value tagged !!bool (boolean), but got !!int", shipped);
		check(nested("on_exit: true\n    threshold_bytes: 0"), file ~ ":5: " ~ key ~ badThreshold, shipped);
		check(block("memory: 5"), file ~ "(2:10): " ~ key
			~ ".memory: Expected a value tagged !!bool (boolean), but got !!int", shipped);
		check(block("memory: true\n  status_file: maybe"), file ~ ":4: " ~ key
			~ ": status_file must be yes or no, got 'maybe'", shipped);
	}

	static string type(string line) { return block("memory: true") ~ "task_types:\n  two:\n    " ~ line ~ "\n"; }
	check(type("memory: 5"), file
		~ "(5:12): task_types.two.memory: Expected a value tagged !!bool (boolean), but got !!int");
	check(type("disk_cleanup: {on_exit: 5}"), file
		~ "(5:28): task_types.two.disk_cleanup.on_exit: Expected a value tagged !!bool (boolean), but got !!int");
	// Type "two" merges with the base's mapping, "four" exists in one layer only.
	foreach (name; ["two", "four"])
		check(block("memory: true") ~ "task_types:\n  " ~ name ~ ":\n    disk_cleanup:\n      on_exit: true\n"
			~ "      threshold_bytes: 0\n", file ~ ":8: task_types." ~ name ~ badThreshold);

	// The lower layer holds the bad value, and the higher one also sets disk_cleanup.
	enum shippedFile = "defs/task-types.yaml";
	check(nested("on_exit: true"), shippedFile ~ ":7: " ~ key ~ badThreshold,
		base ~ "task_type_defaults:\n  disk_cleanup:\n    threshold_bytes: 0\n");
	check(type("disk_cleanup: {on_exit: false}"), shippedFile ~ ":4: task_types.two" ~ badThreshold,
		"task_types:\n  two:\n    disk_cleanup:\n      threshold_bytes: 0\n");
	check(type("status_file: maybe"), "task type 'two': status_file must be yes or no, got 'maybe'");
}

@("A disabled type with bad disk cleanup values still loads")
unittest
{
	foreach (block; ["", "task_type_defaults: {disk_cleanup: {on_exit: false}}\n"])
	{
		auto config = composeTaskTypeLayers([TaskTypeLayerSource("a.yaml", block
			~ "task_types: {off: {enabled: false, disk_cleanup: {threshold_bytes: 0}}, on: {}}\n")]);
		assert(config.types.byName("off") is null && config.types.byName("on") !is null);
	}
}

@("Disk cleanup lookup covers deleted types and projects that never loaded")
unittest
{
	auto scratch = TestDir("ttd");
	auto f = Fixture(scratch.path);
	f.put(f.shipped, "task_types: {worker: {}, own: {disk_cleanup: {on_exit: true}}}\n");
	f.put(f.user, "task_type_defaults: {disk_cleanup: {on_exit: false, threshold_bytes: 5}}\n");
	f.put(f.project("p"), "task_types: {worker: {bogus: 1}}\n");
	auto catalog = f.catalog;
	auto project = f.file("p");
	assert(!catalog.hasTaskTypes(project) && catalog.loadError(project).length);
	foreach (path; ["", project])
	{
		assert(catalog.diskCleanupFor(path, "worker") == DiskCleanupConfig(false, 5));
		assert(catalog.diskCleanupFor(path, "gone") == DiskCleanupConfig(false, 5));
		assert(catalog.diskCleanupFor(path, "own") == DiskCleanupConfig(true, 5));
	}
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
	enum defaults = ["", "~", "{}", "{disk_cleanup: ~}", "{disk_cleanup: {}}",
		"{disk_cleanup: {on_exit: ~, threshold_bytes: 1}}", "{\"disk_cleanup\": {\"on_exit\": false}}",
		"{status_file: 'yes', memory: false, allow_wait_until: false}", "{allow_wait_until: ~, status_file: ~, memory: ~}",
		"{<<: {memory: true, disk_cleanup: {on_exit: false}}}"];
	enum values = ["", "~", "{}", "{disk_cleanup: }", "{disk_cleanup: {}}", "{disk_cleanup: {threshold_bytes: ~}}",
		"{\"disk_cleanup\": {'on_exit': true}}", "{enabled: ~}", "{enabled: false}", "{enabled: false, disk_cleanup: 3}",
		"{enabled: false, 5: x}", "{enabled: false, disk_cleanup: {5: x}}", "{<<: {disk_cleanup: {on_exit: false}}}",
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
