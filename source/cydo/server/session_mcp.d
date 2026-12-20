module cydo.server.session_mcp;

import std.datetime.systime : Clock;
import std.string : representation;

import ae.sys.data : Data;
import ae.utils.promise : Promise;

import cydo.agent.session : AgentSession, McpStatusReply, McpStatusSession;
import cydo.domain.tasks.model : TaskData, stdTimeToUnixMillis;
import cydo.foundation.client : Client;
import cydo.foundation.json : toJson;
import cydo.protocol : ErrorMessage, McpStatusSnapshot, TaskMcpStatusMessage, WsMessage, WsRequestType;

package(cydo.server):

struct SessionMcpHost
{
	TaskData* delegate(int tid) getTask;
	AgentSession delegate(int tid) writableSession;
	AgentSession delegate(int tid) currentSession;
	bool delegate(int tid) sessionEnding;
	void delegate(int tid, Data frame) sendToSubscribed;
	void delegate(Client ws, WsMessage request, string error) finishTaskWrite;
	void delegate(Client, Data) reply;
}

final class SessionMcp
{
	private static final class Flight
	{
		McpStatusSession session;
		ulong generation;
		ulong published;
		size_t inFlight;
		bool dirty;

		this(McpStatusSession session) { this.session = session; }
	}

	private SessionMcpHost host;
	private Flight[int] flights;

	this(SessionMcpHost host) { this.host = host; }

	void handle(Client ws, WsMessage request)
	{
		if (!request.correlation_id.length)
		{
			host.reply(ws, Data(toJson(ErrorMessage("error", request.type ~ " requires correlation_id", request.tid)).representation));
			return;
		}

		void respond(string error) { host.finishTaskWrite(ws, request, error); }
		const tid = request.tid;
		auto session = cast(McpStatusSession) host.writableSession(tid);
		if (session is null || !session.alive)
			return respond("Task has no writable MCP session");
		if (request.type == WsRequestType.request_mcp_status)
		{
			query(tid, flightFor(tid, session), &respond);
			return;
		}
		if (!request.mcp_server.length)
			return respond("An MCP server name is required");
		if (request.mcp_server == session.reservedMcpServerName)
			return respond("CyDo's own MCP server cannot be reconnected or toggled");

		Promise!void action;
		if (request.type == WsRequestType.mcp_toggle)
		{
			if (request.enabled.isNull)
				return respond("An enabled value is required");
			action = session.mcpToggle(request.mcp_server, request.enabled.get);
		}
		else
		{
			assert(request.type == WsRequestType.mcp_reconnect);
			action = session.mcpReconnect(request.mcp_server);
		}
		void settled(string error)
		{
			respond(error);
			if (cast(McpStatusSession) host.currentSession(tid) is session && session.alive)
				invalidate(tid, session);
		}
		action.then(() => settled(null), (Exception error) => settled(error.msg));
	}

	void statusChanged(int tid)
	{
		auto session = cast(McpStatusSession) host.currentSession(tid);
		if (session !is null && session.alive)
			return invalidate(tid, session);

		flights.remove(tid);
		auto task = host.getTask(tid);
		if (task !is null && !task.mcpStatus.isNull && task.mcpStatus.get.live)
		{
			auto snapshot = task.mcpStatus.get;
			snapshot.live = false;
			publish(task, snapshot);
		}
	}

	private Flight flightFor(int tid, McpStatusSession session)
	{
		if (auto flight = tid in flights)
			if ((*flight).session is session)
				return *flight;
		return flights[tid] = new Flight(session);
	}

	private void invalidate(int tid, McpStatusSession session)
	{
		if (host.sessionEnding(tid))
			return;
		auto flight = flightFor(tid, session);
		if (flight.inFlight)
			flight.dirty = true;
		else
			query(tid, flight);
	}

	private void query(int tid, Flight flight, void delegate(string) respond = null)
	{
		const generation = ++flight.generation;
		++flight.inFlight;
		void settled(McpStatusReply reply, string error)
		{
			--flight.inFlight;
			auto session = flight.session;
			if (cast(McpStatusSession) host.currentSession(tid) is session && session.alive
				&& !host.sessionEnding(tid))
			{
				auto task = host.getTask(tid);
				assert(task !is null);
				if (generation > flight.published)
				{
					flight.published = generation;
					McpStatusSnapshot snapshot;
					if (error.length)
					{
						if (!task.mcpStatus.isNull)
							snapshot = task.mcpStatus.get;
						snapshot.error = error;
					}
					else
					{
						snapshot.live = true;
						snapshot.toggle_persistence = session.mcpTogglePersistence;
						snapshot.observed_at = stdTimeToUnixMillis(Clock.currStdTime);
						snapshot.servers = reply.servers;
						snapshot.source = reply.source;
					}
					publish(task, snapshot);
				}
				if (!flight.inFlight && flight.dirty)
				{
					flight.dirty = false;
					query(tid, flight);
				}
			}
			if (respond !is null)
				respond(error);
		}
		flight.session.mcpStatus().then((McpStatusReply reply) => settled(reply, null),
			(Exception error) => settled(McpStatusReply.init, error.msg));
	}

	private void publish(TaskData* task, McpStatusSnapshot snapshot)
	{
		task.mcpStatus = snapshot;
		host.sendToSubscribed(task.tid, Data(toJson(TaskMcpStatusMessage(tid: task.tid,
			snapshot: snapshot)).representation));
	}
}
