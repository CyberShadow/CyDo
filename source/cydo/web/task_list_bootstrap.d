module cydo.web.task_list_bootstrap;

import core.time : MonoTime, msecs;
import std.algorithm : canFind;
import std.logger : infof;
import std.string : representation;

import ae.net.http.websocket : WebSocketAdapter;
import ae.sys.timing : TimerTask, setTimeout;
import ae.sys.data : Data;

import cydo.protocol : TaskListEntry;
import cydo.web.client_hub : ClientHub;
import cydo.web.snapshots : TaskListPlacement, buildTasksList, planTaskListPackets;

final class TaskListBootstrap
{
	private WebSocketAdapter ws;
	private int focusTid;
	private bool[int] listed;
	private size_t nextPacket;
	private TimerTask pending;
	private ClientHub hub;
	private TaskListPlacement[] delegate() capturePlacements;
	private TaskListEntry[] delegate(int[] tids, WebSocketAdapter ws) buildRows;
	private void delegate() finish;

	this(WebSocketAdapter ws, int focusTid, ClientHub hub,
		TaskListPlacement[] delegate() capturePlacements,
		TaskListEntry[] delegate(int[], WebSocketAdapter) buildRows, void delegate() finish)
	{
		this.ws = ws;
		this.focusTid = focusTid;
		this.hub = hub;
		this.capturePlacements = capturePlacements;
		this.buildRows = buildRows;
		this.finish = finish;
	}

	void step()
	{
		pending = null;
		if (!hub.snapshotConnections().canFind!(client => client is ws))
		{
			finish();
			return;
		}

		auto buildStart = MonoTime.currTime;
		auto packets = planTaskListPackets(capturePlacements(), focusTid);
		auto complete = nextPacket + 1 == packets.length;
		int[] tids;
		foreach (index, packet; packets)
			if (complete || index == nextPacket)
				foreach (tid; packet)
					if (tid !in listed)
						tids ~= tid;

		auto rows = buildRows(tids, ws);
		auto jsonStart = MonoTime.currTime;
		auto payload = buildTasksList(rows, complete);
		auto jsonUs = (MonoTime.currTime - jsonStart).total!"usecs";
		hub.sendTo(ws, Data(payload.representation));
		infof("task-list-bootstrap packet=%d rows=%d build_us=%d json_us=%d bytes=%d",
			nextPacket, rows.length, (jsonStart - buildStart).total!"usecs", jsonUs, payload.length);

		if (complete)
		{
			finish();
			return;
		}
		foreach (tid; tids)
			listed[tid] = true;
		++nextPacket;
		pending = setTimeout(&step, 0.msecs);
	}

	void cancel()
	{
		pending.cancel();
	}
}
