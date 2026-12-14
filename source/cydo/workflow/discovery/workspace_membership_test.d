module cydo.workflow.discovery.workspace_membership_test;

version (unittest):

import cydo.protocol : ProjectInfo, WorkspaceDiscoveryState, WorkspaceInfo;
import cydo.workflow.discovery.service : DiscoveryService, DiscoveryServiceHost;

private DiscoveryService membershipFixture()
{
	auto service = new DiscoveryService(DiscoveryServiceHost.init);
	service.workspacesInfo = [
		WorkspaceInfo("beta", [ProjectInfo("b", "/p/b"), ProjectInfo("shared", "/p/shared")],
			"", "", WorkspaceDiscoveryState.ready),
		WorkspaceInfo("alpha", [ProjectInfo("a", "/p/a"), ProjectInfo("shared", "/p/shared"),
			ProjectInfo("empty path", "")],
			"", "", WorkspaceDiscoveryState.ready),
		WorkspaceInfo("alpha", [ProjectInfo("shadowed", "/p/shadowed")],
			"", "", WorkspaceDiscoveryState.ready),
		WorkspaceInfo("", [ProjectInfo("loose", "/p/loose")],
			"", "", WorkspaceDiscoveryState.ready),
	];
	return service;
}

unittest
{
	auto service = membershipFixture();
	assert(service.workspaceHasProject("alpha", "/p/a"));
	assert(!service.workspaceHasProject("beta", "/p/a"));
	assert(!service.workspaceHasProject("", "/p/loose"));
	assert(!service.workspaceHasProject("alpha", ""));
	assert(!service.workspaceHasProject("unknown", "/p/a"));
	assert(!service.workspaceHasProject("alpha", "/p/shadowed"));
}

unittest
{
	auto service = membershipFixture();
	assert(service.workspacesWithProject("/p/shared") == ["alpha", "beta"]);
	assert(service.workspacesWithProject("/p/none").length == 0);
	assert(service.workspacesWithProject("").length == 0);
}

unittest
{
	auto service = membershipFixture();
	assert(service.placementsShareWorkspace("alpha", "/p/a", "alpha", "/p/b"));
	assert(!service.placementsShareWorkspace("alpha", "/p/shared", "beta", "/p/shared"));
	assert(service.placementsShareWorkspace("alpha", "", "", "/p/a"));
	assert(!service.placementsShareWorkspace("beta", "", "", "/p/a"));
	assert(service.placementsShareWorkspace("", "/p/a", "alpha", "/p/b"));
	assert(!service.placementsShareWorkspace("", "/p/a", "beta", "/p/b"));
	assert(service.placementsShareWorkspace("", "/p/a", "", "/p/shared"));
	assert(!service.placementsShareWorkspace("", "/p/a", "", "/p/b"));
	assert(service.placementsShareWorkspace("", "/p/x", "", "/p/x"));
	assert(!service.placementsShareWorkspace("", "", "", ""));
}
