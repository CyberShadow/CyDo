module cydo.runtime.storage.nix_roots_tests;

version (unittest)
{
    import cydo.foundation.testing : externalTestsEnabled, PinKind, requiredPin;
    import ae.net.asockets : socketManager;
    import ae.sys.file : realPath;
    import cydo.runtime.storage.disk_usage : DiskScanInput, DiskSymlink, measureDiskUsage;
    import cydo.runtime.storage.nix_roots : NixClosureReport, nixClosureLabel, reportNixClosures;
    import cydo.workflow.sessions.disk_usage : DiskEvaluation, measureDiskUsageAsync;
    import core.sys.posix.sys.stat : chmod;
    import std.algorithm : startsWith;
    import std.exception : collectExceptionMsg;
    import std.file : SpanMode, dirEntries, exists, mkdirRecurse, rmdirRecurse,
        symlink, tempDir, write, readText;
    import std.json : JSONValue;
    import std.path : buildPath, dirName, relativePath;
    import std.process : environment;
    import std.string : toStringz;
    import std.uuid : randomUUID;

    private JSONValue closureResponse(string target, long size)
    {
        return JSONValue([target: JSONValue(["closureSize": JSONValue(size)])]);
    }

    private enum fakeNix = `#!/bin/sh
if [ -p "$0.wait" ]; then
    IFS= read -r answer < "$0.wait"
    exit "$?"
fi

for target do :; done
printf '%s\n' "$target" >> "$0.calls"
if [ -f "$0.warning" ]; then
    IFS= read -r warning < "$0.warning"
    printf '%s\n' "$warning" >&2
fi
IFS= read -r payload < "$0.response"
printf '%s' "$payload"
IFS= read -r status < "$0.status"
exit "$status"
`;

    private struct Fixture
    {
        private string container;
        string root;
        string executable;
        string store;
        string target;

        this(string parent, int status = 0)
        {
            import std.conv : to;

            container = buildPath(parent, "cydo-nix-roots-" ~ randomUUID().toString());
            enum physical = "physical-\"\\'";
            mkdirRecurse(buildPath(container, physical));
            auto aliasPath = buildPath(container, "alias");
            symlink(physical, aliasPath);
            root = realPath(aliasPath);
            store = buildPath(root, "store");
            target = buildPath(store, "test-package", "bin", "fixture");
            mkdirRecurse(dirName(target));
            write(target, "fixture");
            executable = buildPath(root, "fake-nix");
            write(executable, fakeNix);
            assert(chmod(executable.toStringz, 493) == 0);
            write(executable ~ ".status", status.to!string ~ "\n");
        }

        void respond(string payload)
        {
            write(executable ~ ".response", payload ~ "\n");
        }

        void respond(JSONValue payload)
        {
            respond(payload.toString());
        }

        ~this() { rmdirRecurse(container); }
    }
}

@("nix roots resolve arbitrary link names and relative targets, then deduplicate") unittest
{
    auto fixture = Fixture(tempDir());
    auto target = fixture.target;
    auto storeRoot = dirName(dirName(target));
    fixture.respond(closureResponse(storeRoot, 123));
    auto first = buildPath(fixture.root, "arbitrary package link");
    auto second = buildPath(fixture.root, "another-name");
    symlink(target, first);
    symlink(target, second);
    auto relative = buildPath(fixture.root, "relative");
    auto relativeTarget = relativePath(target, fixture.root);
    symlink(relativeTarget, relative);
    auto links = [DiskSymlink(first, target), DiskSymlink(second, target),
        DiskSymlink(relative, relativeTarget)];
    auto report = reportNixClosures(links, fixture.store, fixture.executable);
    assert(report.entries.length == 1);
    assert(report.entries[0].storePath == storeRoot);
    assert(report.entries[0].linkPaths == [first, second, relative]);
    assert(report.entries[0].closureSize == 123);
    assert(nixClosureLabel == "Nix closure references (NAR bytes; may be GC roots)");
    assert(readText(fixture.executable ~ ".calls") == storeRoot ~ "\n");
}

@("nix roots ignore non-store targets without invoking nix") unittest
{
    auto fixture = Fixture(tempDir(), 99);
    fixture.respond(closureResponse(dirName(dirName(fixture.target)), 1));
    auto ordinary = buildPath(fixture.root, "ordinary");
    write(ordinary, "data");
    auto link = buildPath(fixture.root, "named link");
    symlink("ordinary", link);
    auto report = reportNixClosures([DiskSymlink(link, "ordinary")], fixture.store, fixture.executable);
    assert(report.entries.length == 0);
    assert(!exists(fixture.executable ~ ".calls"), "non-store target reached nix");
}


@("nix roots return empty when the optional executable is unavailable") unittest
{
    auto fixture = Fixture(tempDir());
    fixture.respond(closureResponse(dirName(dirName(fixture.target)), 1));
    auto links = [DiskSymlink("/tmp/named", fixture.target)];
    assert(reportNixClosures(links, fixture.store, fixture.executable).entries.length == 1);
    auto originalPath = environment.get("PATH", "");
    scope (exit) environment["PATH"] = originalPath;
    environment["PATH"] = fixture.root;
    assert(reportNixClosures(links, fixture.store).entries.length == 0);
}

@("nix roots skip unsuccessful commands") unittest
{
    auto fixture = Fixture(tempDir(), 1);
    fixture.respond(closureResponse(dirName(dirName(fixture.target)), 1));
    auto link = DiskSymlink("/tmp/arbitrary-name", fixture.target);
    assert(reportNixClosures([link], fixture.store, fixture.executable).entries.length == 0);
    assert(exists(fixture.executable ~ ".calls"));
}

@("nix roots return an empty report when nix never answers") unittest
{
    import core.sys.posix.sys.stat : mkfifo, S_IRUSR, S_IWUSR;

    auto fixture = Fixture(tempDir());
    assert(mkfifo((fixture.executable ~ ".wait").toStringz, S_IRUSR | S_IWUSR) == 0);
    auto link = DiskSymlink("/tmp/arbitrary-name", fixture.target);
    assert(reportNixClosures([link], fixture.store, fixture.executable, 1000).entries.length == 0);
}

@("nix roots query a shared store path once for distinct targets") unittest
{
    auto fixture = Fixture(tempDir());
    fixture.respond(closureResponse(dirName(dirName(fixture.target)), 9));
    auto fileTarget = fixture.target;
    auto binDir = dirName(fileTarget);
    auto storeRoot = dirName(binDir);
    auto pluginTarget = buildPath(binDir, "fixture-plugin");
    write(pluginTarget, "plugin");
    auto fileLink = buildPath(fixture.root, "executable-link");
    auto pluginLink = buildPath(fixture.root, "plugin-link");
    auto rootLink = buildPath(fixture.root, "root-link");
    symlink(fileTarget, fileLink);
    symlink(pluginTarget, pluginLink);
    symlink(storeRoot, rootLink);
    auto report = reportNixClosures([
        DiskSymlink(fileLink, fileTarget), DiskSymlink(pluginLink, pluginTarget),
        DiskSymlink(rootLink, storeRoot)], fixture.store, fixture.executable);
    assert(readText(fixture.executable ~ ".calls") == storeRoot ~ "\n");
    assert(report.entries.length == 1);
    assert(report.entries[0].storePath == storeRoot);
    assert(report.entries[0].linkPaths == [fileLink, pluginLink, rootLink]);
    assert(report.entries[0].closureSize == 9);
}

@("nix roots reject malformed successful responses and ignore JSON null") unittest
{
    auto storeFixture = Fixture(tempDir());
    auto target = storeFixture.target;
    auto storeRoot = dirName(dirName(target));
    auto link = DiskSymlink("/tmp/arbitrary-name", target);
    auto garbage = Fixture(tempDir());
    garbage.respond("garbage");
    auto diagnostic = "Invalid nix path-info response for " ~ storeRoot ~ ":";
    assert(collectExceptionMsg(reportNixClosures([link], storeFixture.store, garbage.executable))
        .startsWith(diagnostic));

    auto emptyObject = JSONValue(cast(JSONValue[string]) null);
    foreach (payload; [
        emptyObject,
        JSONValue(cast(JSONValue[]) null),
        closureResponse("wrong", 1),
        JSONValue([storeRoot: emptyObject]),
        closureResponse(storeRoot, -1),
        JSONValue([storeRoot: JSONValue(["closureSize": JSONValue(1.5)])]),
        JSONValue(["info": closureResponse(storeRoot, 1)]),
    ])
    {
        auto fixture = Fixture(tempDir());
        fixture.respond(payload);
        assert(collectExceptionMsg(reportNixClosures([link], storeFixture.store, fixture.executable))
            .startsWith(diagnostic));
    }
    auto nullFixture = Fixture(tempDir());
    nullFixture.respond(JSONValue([storeRoot: JSONValue.init]));
    assert(reportNixClosures([link], storeFixture.store, nullFixture.executable).entries.length == 0);
    assert(exists(nullFixture.executable ~ ".calls"));
    auto formatOne = Fixture(tempDir());
    formatOne.respond(JSONValue([storeRoot: JSONValue(["narSize": JSONValue(7), "closureSize": JSONValue(23)])]));
    assert(reportNixClosures([link], storeFixture.store, formatOne.executable).entries[0].closureSize == 23);
    auto warning = Fixture(tempDir());
    warning.respond(closureResponse(storeRoot, 5));
    write(warning.executable ~ ".warning", "warning: something\n");
    auto warned = reportNixClosures([link], storeFixture.store, warning.executable);
    assert(warned.entries.length == 1);
    assert(warned.entries[0].closureSize == 5);
}

@("disk worker returns owned usage and Nix report together") unittest
{
    import cydo.runtime.storage.nix_roots : NixClosureEntry, NixClosureReport;
    auto fixture = Fixture(tempDir());
    auto task = buildPath(fixture.root, "task");
    mkdirRecurse(task);
    write(buildPath(task, "data"), "abc");
    DiskScanInput input;
    input.taskDir = task;
    input.temporaryDir = buildPath(fixture.root, "temporary");
    mkdirRecurse(input.temporaryDir);
    auto target = fixture.target;
    auto taskLink = buildPath(task, "build-link");
    auto tempLink = buildPath(input.temporaryDir, "deps-link");
    symlink(target, taskLink);
    symlink(target, tempLink);
    string[] delegate(string) list = (string dir) {
        assert(!dir.startsWith(fixture.store ~ "/"), "worker traversed Nix store");
        string[] paths;
        foreach (entry; dirEntries(dir, SpanMode.shallow)) paths ~= entry.name;
        return paths;
    };
    auto baseline = measureDiskUsage(input, list);
    assert(baseline.symlinks.length == 2);
    bool completed;
    string error;
    DiskEvaluation withClosure;
    measureDiskUsageAsync(input, list, (DiskSymlink[] links) {
        assert(links.length == 2);
        assert(links[0].linkPath == taskLink);
        assert(links[1].linkPath == tempLink);
        return NixClosureReport([NixClosureEntry([taskLink, tempLink], target, 41)]);
    }).then((DiskEvaluation result) {
        withClosure = result;
        completed = true;
    }, (Exception e) { error = e.msg; }).ignoreResult();
    socketManager.loop();
    assert(completed, error);
    assert(withClosure.usage.taskBytes == baseline.taskBytes);
    assert(withClosure.usage.temporaryBytes == baseline.temporaryBytes);
    assert(withClosure.usage.totalBytes == baseline.totalBytes);
    assert(withClosure.nix.entries.length == 1);
    assert(withClosure.nix.entries[0].closureSize == 41);

    completed = false;
    DiskEvaluation withoutClosure;
    measureDiskUsageAsync(input, list, (DiskSymlink[] links) {
        assert(links.length == 2);
        assert(links[0].linkPath == taskLink);
        assert(links[1].linkPath == tempLink);
        return NixClosureReport.init;
    }).then((DiskEvaluation result) {
        withoutClosure = result;
        completed = true;
    }, (Exception e) { error = e.msg; }).ignoreResult();
    socketManager.loop();
    assert(completed, error);
    assert(withoutClosure.usage.taskBytes == baseline.taskBytes);
    assert(withoutClosure.usage.temporaryBytes == baseline.temporaryBytes);
    assert(withoutClosure.usage.totalBytes == baseline.totalBytes);
    assert(withoutClosure.nix.entries.length == 0);
}

@("disk worker keeps apparent bytes unchanged when Nix reporting is unavailable") unittest
{
    auto fixture = Fixture(tempDir());
    DiskScanInput input;
    input.taskDir = buildPath(fixture.root, "task");
    input.temporaryDir = buildPath(fixture.root, "temporary");
    mkdirRecurse(input.taskDir);
    mkdirRecurse(input.temporaryDir);
    auto target = fixture.target;
    auto taskLink = buildPath(input.taskDir, "build-link");
    auto tempLink = buildPath(input.temporaryDir, "deps-link");
    symlink(target, taskLink);
    symlink(target, tempLink);
    string[] delegate(string) list = (string dir) {
        assert(!dir.startsWith(fixture.store ~ "/"));
        string[] paths;
        foreach (entry; dirEntries(dir, SpanMode.shallow)) paths ~= entry.name;
        return paths;
    };
    auto baseline = measureDiskUsage(input, list);
    auto failed = Fixture(tempDir(), 1);
    failed.respond(closureResponse(target, 1));
    foreach (executable; [null, failed.executable])
    {
        auto originalPath = environment.get("PATH", "");
        scope (exit) environment["PATH"] = originalPath;
        if (executable is null) environment["PATH"] = fixture.root;
        bool completed;
        string error;
        DiskEvaluation evaluation;
        measureDiskUsageAsync(input, list, (DiskSymlink[] links) {
            assert(links.length == 2);
            assert(links[0].linkPath == taskLink);
            assert(links[1].linkPath == tempLink);
            return reportNixClosures(links, fixture.store, executable);
        }).then((DiskEvaluation result) {
            evaluation = result;
            completed = true;
        }, (Exception e) { error = e.msg; }).ignoreResult();
        socketManager.loop();
        assert(completed, error);
        assert(evaluation.usage.taskBytes == baseline.taskBytes);
        assert(evaluation.usage.temporaryBytes == baseline.temporaryBytes);
        assert(evaluation.usage.totalBytes == baseline.totalBytes);
        assert(evaluation.nix.entries.length == 0);
    }
    assert(exists(failed.executable ~ ".calls"));
}

@("nix roots ignore stale links and zero candidates") unittest
{
    auto fixture = Fixture(tempDir());
    fixture.respond(closureResponse(dirName(dirName(fixture.target)), 1));
    auto missing = buildPath(fixture.store, "stale");
    symlink("missing-target", missing);
    auto loop = buildPath(fixture.store, "a");
    symlink("a", loop);
    write(buildPath(fixture.store, "file"), "");
    auto throughFile = buildPath(fixture.store, "through-file");
    symlink("file/x", throughFile);

    assert(reportNixClosures([
        DiskSymlink(missing, "missing-target"),
        DiskSymlink(loop, "a"),
        DiskSymlink(throughFile, "file/x"),
    ], fixture.store, fixture.executable).entries.length == 0);
    assert(reportNixClosures([], fixture.store, fixture.executable).entries.length == 0);
    assert(!exists(fixture.executable ~ ".calls"));
}

@("disk worker rejects reporter diagnostics") unittest
{
    auto fixture = Fixture(tempDir());
    auto task = buildPath(fixture.root, "task");
    mkdirRecurse(task);
    DiskScanInput input;
    input.taskDir = task;
    input.temporaryDir = buildPath(fixture.root, "temporary");
    mkdirRecurse(input.temporaryDir);
    bool rejected;
    measureDiskUsageAsync(input, (string dir) {
        assert(!dir.startsWith(fixture.store ~ "/"), "worker traversed Nix store");
        string[] paths;
        if (exists(dir))
            foreach (entry; dirEntries(dir, SpanMode.shallow)) paths ~= entry.name;
        return paths;
    }, (DiskSymlink[] links) {
        import cydo.runtime.storage.nix_roots : NixClosureReport;
        throw new Exception("invalid nix diagnostic");
        return NixClosureReport.init;
    }).then((DiskEvaluation result) {
        assert(false, "expected worker rejection");
    }, (Exception error) {
        assert(error.msg == "invalid nix diagnostic");
        rejected = true;
    }).ignoreResult();
    socketManager.loop();
    assert(rejected);
}

@("nix roots query a live store path with the real executable") unittest
{
    import std.stdio : writefln;

    if (!externalTestsEnabled("live Nix closure query")) return;
    auto nix = requiredPin("CYDO_TEST_NIX_BIN");
    auto state = requiredPin("CYDO_TEST_NIX_STATE_DIR", PinKind.directory);
    auto target = requiredPin("CYDO_TEST_NIX_STORE_FIXTURE", PinKind.directory);
    string[string] previous;
    string[string] settings = [
        "NIX_REMOTE": "local",
        "NIX_STATE_DIR": state,
        "NIX_LOG_DIR": buildPath(state, "logs"),
    ];
    foreach (name, value; settings)
    {
        if (name in environment)
            previous[name] = environment[name];
        environment[name] = value;
    }
    scope (exit)
        foreach (name, value; settings)
            if (auto original = name in previous)
                environment[name] = *original;
            else
                environment.remove(name);

    auto fixture = Fixture(tempDir());
    auto link = buildPath(fixture.root, "deps-link");
    symlink(target, link);
    auto report = reportNixClosures([DiskSymlink(link, target)], "/nix/store", nix);
    assert(report.entries.length == 1);
    assert(report.entries[0].storePath.startsWith("/nix/store/"));
    assert(report.entries[0].linkPaths == [link]);
    assert(report.entries[0].closureSize > 0);
    writefln("Live Nix closure query for %s: closureSize=%s", target, report.entries[0].closureSize);
}
