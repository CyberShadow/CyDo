/// Client of `cydo wait-task`: asks the backend to hold a request until a task
/// has ended.
module cydo.mcp.wait_task;

import core.time : Duration;
import std.conv : to;

import ae.net.asockets : socketManager;
import ae.net.http.client : HttpClient;
import ae.net.http.common : HttpRequest, HttpResponse;
import ae.sys.data : Data;
import ae.sys.dataset : DataVec, joinData;
import ae.utils.array : asBytes;

import cydo.foundation.json : jsonParse, toJson;
import cydo.foundation.platform.local_endpoint : localEndpointConnector;
import cydo.mcp.payloads : McpContentResult, WaitTaskRequest;

struct WaitTaskOutcome
{
	bool ended;
	/// The status of an ended task, or why the wait failed.
	string text;
}

/// Wait until task `tid` has ended.
WaitTaskOutcome waitForTask(string tid, string socketPath)
{
	auto outcome = WaitTaskOutcome(false, "CyDo did not answer");
	auto request = new HttpRequest;
	request.resource = "/mcp/wait-task";
	request.method = "POST";
	request.headers["Content-Type"] = "application/json";
	request.headers["Host"] = "localhost";
	request.headers["Accept-Encoding"] = "identity"; // the client does not decompress
	request.data = DataVec(Data(toJson(WaitTaskRequest(tid.to!int)).asBytes));

	auto client = new HttpClient(Duration.zero, localEndpointConnector(socketPath));
	client.handleResponse = (HttpResponse response, string disconnectReason) {
		if (response is null)
			outcome.text = "Lost the connection to CyDo: " ~ disconnectReason;
		else if (response.status / 100 != 2)
			outcome.text = "CyDo returned HTTP " ~ response.status.to!int.to!string;
		else
		{
			auto result = (cast(string) response.data[].joinData().toGC()).jsonParse!McpContentResult;
			outcome = WaitTaskOutcome(!result.isError, result.content[0].text);
		}
	};
	client.request(request);
	socketManager.loop();
	return outcome;
}
