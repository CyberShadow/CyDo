module cydo.server.attention_feed;

import std.string : representation;

import cydo.foundation.client : Client;
import ae.sys.data : Data;
import cydo.foundation.json : toJson;

import std.typecons : Nullable;

import cydo.domain.tasks.model : TaskData;
import cydo.foundation.platform.path : bestEffortProjectPathIdentity;
import cydo.protocol : AttentionProject, AttentionSnapshotMessage;
import cydo.runtime.config : WorkspaceConfig;
import cydo.workflow.discovery.scanner : discoveryProjectName;
import cydo.workflow.workspace.task_path_resolver : TaskPathResolver;
import cydo.web.client_hub : ClientHub;

package(cydo):

Nullable!AttentionProject attentionProjectFor(ref const TaskData task, const(WorkspaceConfig)[] workspaces)
{
	foreach (ref workspace; workspaces)
	{
		if (workspace.name != task.workspace)
			continue;
		auto root = bestEffortProjectPathIdentity(workspace.root);
		if (TaskPathResolver.pathIsUnderRoot(task.projectPath, root))
			return Nullable!AttentionProject(AttentionProject(task.workspace,
				discoveryProjectName(task.projectPath, root)));
		break;
	}
	return Nullable!AttentionProject.init;
}

void openAttentionFeed(ClientHub hub, Client ws, AttentionSnapshotMessage snapshot)
{
	hub.sendAttentionTo(ws, Data(toJson(snapshot).representation));
	hub.addAttention(ws);
}
