module cydo.server.attention_feed;

import std.string : representation;

import cydo.foundation.client : Client;
import ae.sys.data : Data;
import cydo.foundation.json : toJson;

import cydo.domain.tasks.model : TaskData;
import cydo.protocol : AttentionSnapshotMessage, TaskAttentionMessage;
import cydo.web.client_hub : ClientHub;

package(cydo):

void openAttentionFeed(ClientHub hub, Client ws,
	scope void delegate(scope void delegate(ref TaskData)) forEachTask)
{
	int[] tids;
	forEachTask((ref TaskData task) {
		if (task.needsAttention)
			tids ~= task.tid;
	});
	hub.sendAttentionTo(ws, Data(toJson(AttentionSnapshotMessage("attention_snapshot", tids)).representation));
	hub.addAttention(ws);
}

void publishTaskAttention(ClientHub hub, const TaskData* task)
{
	hub.sendAttention(Data(toJson(TaskAttentionMessage("task_attention",
		task.tid, task.needsAttention, task.title, task.notificationBody)).representation));
}
