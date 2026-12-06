module cydo.workflow.sessions.nix_roots_test;

version (unittest):

import std.algorithm : startsWith;
import std.file : SpanMode, dirEntries, exists, mkdirRecurse, symlink, write;
import std.path : buildPath;

import ae.net.asockets : socketManager;

import cydo.foundation.testing : ScopedEnv;
import cydo.runtime.storage.disk_usage : DiskScanInput, DiskSymlink, measureDiskUsage;
import cydo.runtime.storage.nix_roots : NixClosureReport, reportNixClosures;
import cydo.runtime.storage.nix_roots_tests : Fixture, closureResponse;
import cydo.workflow.sessions.disk_usage : DiskEvaluation, measureDiskUsageAsync;

@("disk worker returns owned usage and Nix report together") unittest
{
    import cydo.runtime.storage.nix_roots : NixClosureEntry, NixClosureReport;
    auto fixture = Fixture(0);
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
    auto fixture = Fixture(0);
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
    auto failed = Fixture(1);
    failed.respond(closureResponse(target, 1));
    foreach (executable; [null, failed.executable])
    {
        auto env = ScopedEnv(executable is null ? ["PATH": fixture.root] : null);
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

@("disk worker rejects reporter diagnostics") unittest
{
    auto fixture = Fixture(0);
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
