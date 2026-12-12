module cydo.agent.queue_operation;

import cydo.foundation.json : JSONPartial;

/// Claude queue rows are session-level bookkeeping. Only the parsed
/// top-level type determines membership, including both wire spellings.
package(cydo) bool isQueueOperationType(string type)
{
	return type == "queue-operation" || type == "queue/operation";
}

/// Check the top-level event type without looking inside message content.
bool parseQueueOperation(string line, out QueueOperationProbe probe)
{
	import cydo.foundation.json : jsonParse;
	try
	{
		probe = jsonParse!QueueOperationProbe(line);
		return isQueueOperationType(probe.type);
	}
	catch (Exception) return false;
}

@("queue operation classification accepts both spellings and JSON layout variations")
unittest
{
	QueueOperationProbe probe;
	foreach (row; [
		`{"type":"queue-operation","operation":"enqueue"}`,
		`{"type":"queue/operation","operation":"enqueue"}`,
		`{"operation":"enqueue","type":"queue-operation"}`,
		`{ "operation" : "enqueue", "type" : "queue-operation" }`,
	])
		assert(parseQueueOperation(row, probe), row);
}

@("queue operation parsing uses the outer type and fields")
unittest
{
	QueueOperationProbe probe;
	assert(!parseQueueOperation(
		`{"item_type":"tool_use","input":{"type":"queue/operation","operation":"dequeue"},"type":"item/started"}`,
		probe));
	assert(parseQueueOperation(
		`{"input":{"type":"item/started","operation":"dequeue","content":"decoy"},`
		~ `"operation":"enqueue","content":"queued prompt","type":"queue\/operation"}`, probe));
	assert(probe.operation == "enqueue" && probe.content == "queued prompt");
}

/// Parsed queue-operation fields.
@JSONPartial
struct QueueOperationProbe
{
	string type;
	string operation;
	string content;
}

@("Malformed JSON is rejected by the queue operation classifier")
unittest
{
	enum enqueue = `{"type":"queue-operation","operation":"enqueue"}`;
	QueueOperationProbe probe;
	assert(parseQueueOperation(enqueue, probe));
	foreach (line; ["", `"queue-operation"`, enqueue ~ " garbage"])
		assert(!parseQueueOperation(line, probe), line);
}
