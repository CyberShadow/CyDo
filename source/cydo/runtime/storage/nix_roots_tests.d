module cydo.runtime.storage.nix_roots_tests;

version (unittest) import cydo.foundation.testing : ScopedEnv, TestDir;

version (unittest)
{
    import cydo.foundation.testing : externalTestsEnabled, PinKind, requiredPin;
    import ae.net.asockets : socketManager;
    import ae.sys.file : realPath;
    import cydo.runtime.storage.disk_usage : DiskScanInput, DiskSymlink, measureDiskUsage;
    import cydo.runtime.storage.nix_roots : NixClosureReport, nixClosureLabel, reportNixClosures;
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

    package(cydo) JSONValue closureResponse(string target, long size)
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

    package(cydo) struct Fixture
    {
        private TestDir scratch;
        string root;
        string executable;
        string store;
        string target;

        this(int status)
        {
            import std.conv : to;

            scratch = TestDir("nr");
            auto container = scratch.path;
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

    }
}

@("nix roots resolve arbitrary link names and relative targets, then deduplicate") unittest
{
    auto fixture = Fixture(0);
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
    auto fixture = Fixture(99);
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
    auto fixture = Fixture(0);
    fixture.respond(closureResponse(dirName(dirName(fixture.target)), 1));
    auto links = [DiskSymlink("/tmp/named", fixture.target)];
    assert(reportNixClosures(links, fixture.store, fixture.executable).entries.length == 1);
    auto env = ScopedEnv(["PATH": fixture.root]);
    assert(reportNixClosures(links, fixture.store).entries.length == 0);
}

@("nix roots skip unsuccessful commands") unittest
{
    auto fixture = Fixture(1);
    fixture.respond(closureResponse(dirName(dirName(fixture.target)), 1));
    auto link = DiskSymlink("/tmp/arbitrary-name", fixture.target);
    assert(reportNixClosures([link], fixture.store, fixture.executable).entries.length == 0);
    assert(exists(fixture.executable ~ ".calls"));
}

@("nix roots return an empty report when nix never answers") unittest
{
    import core.sys.posix.sys.stat : mkfifo, S_IRUSR, S_IWUSR;

    auto fixture = Fixture(0);
    assert(mkfifo((fixture.executable ~ ".wait").toStringz, S_IRUSR | S_IWUSR) == 0);
    auto link = DiskSymlink("/tmp/arbitrary-name", fixture.target);
    assert(reportNixClosures([link], fixture.store, fixture.executable, 1000).entries.length == 0);
}

@("nix roots query a shared store path once for distinct targets") unittest
{
    auto fixture = Fixture(0);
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
    auto storeFixture = Fixture(0);
    auto target = storeFixture.target;
    auto storeRoot = dirName(dirName(target));
    auto link = DiskSymlink("/tmp/arbitrary-name", target);
    auto garbage = Fixture(0);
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
        auto fixture = Fixture(0);
        fixture.respond(payload);
        assert(collectExceptionMsg(reportNixClosures([link], storeFixture.store, fixture.executable))
            .startsWith(diagnostic));
    }
    auto nullFixture = Fixture(0);
    nullFixture.respond(JSONValue([storeRoot: JSONValue.init]));
    assert(reportNixClosures([link], storeFixture.store, nullFixture.executable).entries.length == 0);
    assert(exists(nullFixture.executable ~ ".calls"));
    auto formatOne = Fixture(0);
    formatOne.respond(JSONValue([storeRoot: JSONValue(["narSize": JSONValue(7), "closureSize": JSONValue(23)])]));
    assert(reportNixClosures([link], storeFixture.store, formatOne.executable).entries[0].closureSize == 23);
    auto warning = Fixture(0);
    warning.respond(closureResponse(storeRoot, 5));
    write(warning.executable ~ ".warning", "warning: something\n");
    auto warned = reportNixClosures([link], storeFixture.store, warning.executable);
    assert(warned.entries.length == 1);
    assert(warned.entries[0].closureSize == 5);
}

@("nix roots ignore stale links and zero candidates") unittest
{
    auto fixture = Fixture(0);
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

@("nix roots query a live store path with the real executable") unittest
{
    import std.stdio : writefln;

    if (!externalTestsEnabled("live Nix closure query")) return;
    auto nix = requiredPin("CYDO_TEST_NIX_BIN");
    auto state = requiredPin("CYDO_TEST_NIX_STATE_DIR", PinKind.directory);
    auto target = requiredPin("CYDO_TEST_NIX_STORE_FIXTURE", PinKind.directory);
    auto env = ScopedEnv([
        "NIX_REMOTE": "local",
        "NIX_STATE_DIR": state,
        "NIX_LOG_DIR": buildPath(state, "logs"),
    ]);

    auto fixture = Fixture(0);
    auto link = buildPath(fixture.root, "deps-link");
    symlink(target, link);
    auto report = reportNixClosures([DiskSymlink(link, target)], "/nix/store", nix);
    assert(report.entries.length == 1);
    assert(report.entries[0].storePath.startsWith("/nix/store/"));
    assert(report.entries[0].linkPaths == [link]);
    assert(report.entries[0].closureSize > 0);
    writefln("Live Nix closure query for %s: closureSize=%s", target, report.entries[0].closureSize);
}
