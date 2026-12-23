module cydo.workflow.sessions.yield_probes;

/// The host-side Git and report probes behind the yield gates.

import std.file : exists;
import std.logger : warningf;

import cydo.domain.task_types.definition : OutputType;
import cydo.domain.tasks.yield_gate : worktreeBranchGate;
import cydo.foundation.host_process : executeDetached;
import cydo.workflow.sessions.yield_gates : evaluateOutputGate, YieldGitProbes, YieldProbeInput;
import cydo.workflow.workspace.worktree : worktreeHeadStatus;

package(cydo) YieldGitProbes delegate() makeYieldProbeJob(YieldProbeInput input)
{
	return () {
		import std.string : strip;

		YieldGitProbes probes;
		probes.outputs = new typeof(probes.outputs[0])[input.outputs.length];
		foreach (i, output; input.outputs)
		{
			if (output == OutputType.report)
			{
				probes.reportExists = input.reportPath.length > 0 && exists(input.reportPath);
				continue;
			}
			if (!input.hasWorktree)
				continue;

			void readStatus()
			{
				auto status = executeDetached(["git", "-C", input.worktreePath, "status", "--porcelain"]);
				probes.outputs[i].dirtyStatus = status.output.strip;
				probes.outputs[i].statusFailed = status.status != 0;
			}
			if (output == OutputType.commit)
			{
				readStatus();
				if (!probes.outputs[i].statusFailed && probes.outputs[i].dirtyStatus.length > 0)
					continue;
			}
			if (input.forkBasePath.length > 0)
			{
				auto head = executeDetached(["git", "-C", input.forkBasePath, "rev-parse", "HEAD"]);
				if (head.status == 0)
					probes.outputs[i].parentHead = head.output.strip;
				else
					warningf("worktreeForkBaseHead: git rev-parse HEAD failed in %s: %s",
						input.forkBasePath, head.output);
			}
			auto head = probes.outputs[i].parentHead;
			if (head.length > 0)
			{
				auto logResult = executeDetached(["git", "-C", input.worktreePath, "log",
					"--oneline", head ~ "..HEAD"]);
				probes.outputs[i].hasCommits = logResult.status == 0 && logResult.output.strip.length > 0;
			}
			if (output == OutputType.worktree)
				readStatus();
		}
		if (input.hasWorktree && !input.readOnly && !input.nagged.contains(worktreeBranchGate)
			&& evaluateOutputGate(input, probes).isNull)
			probes.branch = worktreeHeadStatus(input.worktreePath, input.worktreeTid);
		return probes;
	};
}
