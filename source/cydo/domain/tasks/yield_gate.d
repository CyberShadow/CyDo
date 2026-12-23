module cydo.domain.tasks.yield_gate;

enum string outputsGate = "outputs";
enum string worktreeBranchGate = "worktree-branch";
enum string diskCleanupGate = "disk-cleanup";

/// IDs of the gates that already asked since the user's last message.
struct NaggedGates
{
	string[] ids;

	bool contains(string gate) const pure
	{
		import std.algorithm : canFind;

		return ids.canFind(gate);
	}

	void mark(string gate)
	{
		if (!contains(gate))
			ids ~= gate;
	}
}
