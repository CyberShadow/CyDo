module cydo.mcp.payloads;

import cydo.foundation.json : JSONFragment;

/// Structured result returned to the parent agent as JSON via MCP.
struct TaskResult
{
	import cydo.foundation.json : JSONOptional;

	string summary;                   // agent's final message (one-sentence summary)
	@JSONOptional string output_file; // path to output artifact, if any
	@JSONOptional string worktree;    // path to worktree, if any
	@JSONOptional string note;        // contextual guidance for the parent agent
	@JSONOptional string error;       // canonical per-task error message
	@JSONOptional int tid;            // child task ID for follow-up via Ask
	@JSONOptional string[] commits;   // commit SHAs from worktree (for commit output type)
	string status = "success";
}

struct CreatedTaskResult
{
	int tid;
	string workspace;
	string project_path;
	string entry_point;
	string status; // "draft" or "started"
}

struct McpContentItem
{
	string type;
	string text;
}

/// Body of `POST /mcp/wait-task`, answered with an `McpContentResult`.
struct WaitTaskRequest
{
	int target;
}

struct McpContentResult
{
	import cydo.foundation.json : JSONOptional;

	McpContentItem[] content;
	bool isError;
	@JSONOptional JSONFragment structuredContent;
}
