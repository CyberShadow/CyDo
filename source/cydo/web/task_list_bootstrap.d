module cydo.web.task_list_bootstrap;

import core.time : MonoTime, msecs;
import std.algorithm : canFind;
import std.logger : infof;
import std.string : representation;

import cydo.foundation.client : Client;
import ae.sys.timing : TimerTask, setTimeout;
import ae.sys.data : Data;

import cydo.protocol : TaskCatalogRow, TaskStatus;
import cydo.web.client_hub : ClientHub;
import cydo.web.snapshots : TaskListPlacement, buildTasksList, planTaskListPackets;

final class TaskListBootstrap
{
	private Client ws;
	private int focusTid;
	private void delegate(Client, int) pushHistory;
	private bool[int] listed;
	private size_t nextPacket;
	private TimerTask pending;
	private ClientHub hub;
	private TaskListPlacement[] delegate() capturePlacements;
	private TaskCatalogRow[] delegate(int[] tids, Client ws) buildRows;
	private long delegate() draftImagesSeq;
	private void delegate() finish;
	private long delegate() revision;
	private string epoch;

	this(Client ws, int focusTid, ClientHub hub,
		TaskListPlacement[] delegate() capturePlacements,
		TaskCatalogRow[] delegate(int[], Client) buildRows, long delegate() draftImagesSeq, void delegate() finish,
		long delegate() revision, string epoch, void delegate(Client, int) pushHistory = null)
	{
		this.ws = ws;
		this.focusTid = focusTid;
		this.pushHistory = pushHistory;
		this.hub = hub;
		this.capturePlacements = capturePlacements;
		this.buildRows = buildRows;
		this.draftImagesSeq = draftImagesSeq;
		this.finish = finish;
		this.revision = revision;
		this.epoch = epoch;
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
		auto historyTid = nextPacket == 0 && pushHistory !is null
			&& rows.canFind!(row => row.tid == focusTid && row.status != TaskStatus.importable) ? focusTid : 0;
		auto jsonStart = MonoTime.currTime;
		auto payload = buildTasksList(rows, complete, draftImagesSeq(), complete ? revision() : 0, epoch, historyTid);
		auto jsonUs = (MonoTime.currTime - jsonStart).total!"usecs";
		hub.sendTo(ws, Data(payload.representation));
		infof("task-list-bootstrap packet=%d rows=%d build_us=%d json_us=%d bytes=%d",
			nextPacket, rows.length, (jsonStart - buildStart).total!"usecs", jsonUs, payload.length);

		if (historyTid)
			pushHistory(ws, historyTid);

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
