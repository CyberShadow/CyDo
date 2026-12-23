module cydo.domain.storage.persistence;

version (unittest) import cydo.foundation.testing : TestDir;

import std.array : join, split;
import std.typecons : Nullable;

import ae.sys.database : Database;
import ae.sys.dataset : DataVec;
import ae.sys.sqlite3 : SQLite;
import cydo.domain.tasks.yield_gate : NaggedGates;
import cydo.protocol : DraftImage, TaskStatus, UsageCapacityTokens;

package(cydo) ubyte[32] draftHash(string text)
{
	import std.digest.sha : sha256Of;
	return sha256Of(text);
}

package(cydo) void logDraftWrite(int tid, string status, string site,
	string oldDraft, string newDraft, string browser = "")
{
	import std.digest : LetterCase, toHexString;
	import std.logger : infof;

	auto oldHash = toHexString!(LetterCase.lower)(draftHash(oldDraft));
	auto newHash = toHexString!(LetterCase.lower)(draftHash(newDraft));
	infof("draft-write tid=%d status=%s site=%s old_len=%d old_hash=%s new_len=%d new_hash=%s%s",
		tid, status, site, oldDraft.length, oldHash[0 .. 8], newDraft.length, newHash[0 .. 8], browser);
}

/// Open the CyDo database, preferring the legacy data/cydo.db on POSIX.
Persistence openDatabase(Durability durability)
{
	import cydo.runtime.config.paths : userDatabasePath;

	return Persistence(userDatabasePath(), durability);
}

enum Durability { durable, fast }

enum QuestionState
{
	open,
	answered,
	failed, // In memory only while the failure notice is owed.
	cancelled,
}

struct QuestionRecord
{
	int qid, askerTid, answererTid;
	string text, answer;
	QuestionState state;
	// Runtime delivery state. Open questions are queued again after restart.
	bool presented;
	bool reminded;
}

struct PersistedBatch
{
	int parentTid;
	ulong batchId;
	int[] childTids;
	string[] results;
}

private enum questionsSchema =
	"CREATE TABLE questions (" ~
	"qid INTEGER PRIMARY KEY AUTOINCREMENT, asker_tid INTEGER NOT NULL, " ~
	"answerer_tid INTEGER NOT NULL, text TEXT NOT NULL, answer TEXT, " ~
	"cancelled INTEGER NOT NULL DEFAULT 0);";

private enum sessionMetaCacheSchema =
	"CREATE TABLE session_meta_cache (" ~
	"    driver TEXT NOT NULL," ~
	"    profile_root TEXT NOT NULL," ~
	"    session_id TEXT NOT NULL," ~
	"    mtime INTEGER NOT NULL," ~
	"    project_path TEXT NOT NULL DEFAULT ''," ~
	"    title TEXT NOT NULL DEFAULT ''," ~
	"    has_messages INTEGER NOT NULL DEFAULT 1," ~
	"    PRIMARY KEY (driver, profile_root, session_id)" ~
	");";

package(cydo) struct OutboxItem
{
	string id;
	string text;
	DraftImage[] images;
	long seq;
}

// ae 0.0.4190's Nullable binder omits the parameter index for non-null values.
private void bindPlanUsageNullable(T)(SQLite.PreparedStatement stmt, int index, Nullable!T value)
{
	if (value.isNull)
		stmt.bind(index, cast(void*) null);
	else
		stmt.bind(index, value.get);
}

struct PlanUsageRun
{
	long id;
	string rowId;
	int origin;
	long firstObservedAt;
	long lastObservedAt;
	Nullable!double utilization;
	Nullable!long resetsAt;
	Nullable!long periodSeconds;
}

struct RawUsageTokenBucket
{
	long midpoint;
	bool imported;
	UsageCapacityTokens tokens;
}

struct Persistence
{
	Database db;

	this(string dbPath, Durability durability)
	{
		import std.exception : enforce;
		import std.file : mkdirRecurse;
		import std.path : dirName;

		import ae.sys.database : selectValue;

		version (Windows)
		{
			import cydo.foundation.platform.fs : makePrivateDirectory;

			makePrivateDirectory(dirName(dbPath));
		}
		else
			mkdirRecurse(dirName(dbPath));
		db = Database(dbPath, [
			// Migration 0: original sessions table
			"CREATE TABLE sessions (" ~
			"    sid INTEGER PRIMARY KEY AUTOINCREMENT," ~
			"    claude_session_id TEXT" ~
			");",
			// Migration 1
			"ALTER TABLE sessions ADD COLUMN title TEXT;",
			// Migration 2
			"ALTER TABLE sessions ADD COLUMN workspace TEXT NOT NULL DEFAULT '';" ~
			"ALTER TABLE sessions ADD COLUMN project_path TEXT NOT NULL DEFAULT '';",
			// Migration 3
			"ALTER TABLE sessions ADD COLUMN parent_sid INTEGER;" ~
			"ALTER TABLE sessions ADD COLUMN relation_type TEXT NOT NULL DEFAULT '';",
			// Migration 4: transition to task-centric model
			"CREATE TABLE tasks (" ~
			"    tid INTEGER PRIMARY KEY AUTOINCREMENT," ~
			"    claude_session_id TEXT," ~
			"    description TEXT NOT NULL DEFAULT ''," ~
			"    task_type TEXT NOT NULL DEFAULT 'blank'," ~
			"    parent_tid INTEGER," ~
			"    relation_type TEXT NOT NULL DEFAULT ''," ~
			"    workspace TEXT NOT NULL DEFAULT ''," ~
			"    project_path TEXT NOT NULL DEFAULT ''," ~
			"    title TEXT NOT NULL DEFAULT ''," ~
			"    status TEXT NOT NULL DEFAULT 'pending'" ~
			");" ~
			"INSERT INTO tasks (tid, claude_session_id, title, workspace, project_path, parent_tid, relation_type, status)" ~
			"    SELECT sid, claude_session_id, COALESCE(title,''), COALESCE(workspace,''), COALESCE(project_path,'')," ~
			"           parent_sid, COALESCE(relation_type,''), 'completed' FROM sessions;" ~
			"DROP TABLE sessions;",
			// Migration 5: worktree path (legacy, replaced by migration 6)
			"ALTER TABLE tasks ADD COLUMN worktree_path TEXT NOT NULL DEFAULT '';",
			// Migration 6: replace worktree_path with has_worktree flag
			"ALTER TABLE tasks ADD COLUMN has_worktree INTEGER NOT NULL DEFAULT 0;" ~
			"UPDATE tasks SET has_worktree = 1 WHERE worktree_path != '';",
			// Migration 7: rename claude_session_id → agent_session_id
			"ALTER TABLE tasks RENAME COLUMN claude_session_id TO agent_session_id;",
			// Migration 8: agent type (claude, codex, etc.)
			"ALTER TABLE tasks ADD COLUMN agent_type TEXT NOT NULL DEFAULT 'claude';",
			// Migration 9: archived flag for completed/inactive tasks
			"ALTER TABLE tasks ADD COLUMN archived INTEGER NOT NULL DEFAULT 0;",
			// Migration 10: draft text for unsent input
			"ALTER TABLE tasks ADD COLUMN draft TEXT NOT NULL DEFAULT '';",
			// Migration 11: task dependency tracking for resumable sub-task awaits.
			// Also fix legacy tasks left with status "active" from before status
			// was persisted — they should be "alive" (idle) so they don't get
			// nudged on restart.
			"CREATE TABLE task_deps (" ~
			"    parent_tid INTEGER NOT NULL," ~
			"    child_tid INTEGER NOT NULL," ~
			"    PRIMARY KEY (parent_tid, child_tid)" ~
			");" ~
			"UPDATE tasks SET status = 'alive' WHERE status = 'active';",
			// Migration 12: persist sub-task result text for batch delivery after restart.
			"ALTER TABLE tasks ADD COLUMN result_text TEXT DEFAULT '';",
			// Migration 13: task timestamps (created_at, last_active)
			"ALTER TABLE tasks ADD COLUMN created_at INTEGER;" ~
			"ALTER TABLE tasks ADD COLUMN last_active INTEGER;",
			// Migration 14: cache for externally-discovered session metadata
			"CREATE TABLE session_meta_cache (" ~
			"    agent_type TEXT NOT NULL," ~
			"    session_id TEXT NOT NULL," ~
			"    mtime INTEGER NOT NULL," ~
			"    project_path TEXT NOT NULL DEFAULT ''," ~
			"    title TEXT NOT NULL DEFAULT ''," ~
			"    PRIMARY KEY (agent_type, session_id)" ~
			");",
			// Migration 15: replace has_worktree boolean with worktree_tid
			// (0 = no worktree, tid = owns worktree, other tid = shares worktree)
			"ALTER TABLE tasks ADD COLUMN worktree_tid INTEGER NOT NULL DEFAULT 0;" ~
			"UPDATE tasks SET worktree_tid = tid WHERE has_worktree = 1;",
			// Migration 16: persist selected entry point for user-facing tasks
			"ALTER TABLE tasks ADD COLUMN entry_point TEXT NOT NULL DEFAULT '';",
			// Migration 17: track whether sessions have user messages (filter ghost sessions)
			// Default 1 so existing cached entries are assumed to have messages.
			"ALTER TABLE session_meta_cache ADD COLUMN has_messages INTEGER NOT NULL DEFAULT 1;",
			// Migration 18: purge ghost importable tasks (hex-prefix titles from sessions
			// with no user messages) and their cache entries so they get re-scanned.
			"DELETE FROM tasks WHERE status = 'importable'" ~
			"  AND title GLOB '[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]…';" ~
			"DELETE FROM session_meta_cache" ~
			"  WHERE title GLOB '[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]…';",
			// Migration 19: persist needs_attention flag
			"ALTER TABLE tasks ADD COLUMN needs_attention INTEGER NOT NULL DEFAULT 0;",
			// Migration 20: immutable task-local commit collection boundary
			"ALTER TABLE tasks ADD COLUMN task_start_head TEXT NOT NULL DEFAULT '';",
			// Migration 21: cache native session metadata by its exact profile namespace.
			"DROP TABLE session_meta_cache;" ~
			sessionMetaCacheSchema,
			// Migration 22: Claude rows cached a directory-name guess and must be rescanned.
			"DELETE FROM session_meta_cache WHERE driver = 'claude';",
			// Migration 23: durable independent pre-yield retry opportunities.
			"ALTER TABLE tasks ADD COLUMN yield_gates_nagged INTEGER NOT NULL DEFAULT 0;",
			// Migration 24: retain outstanding questions and Task batch grouping.
			questionsSchema ~
			"ALTER TABLE task_deps ADD COLUMN batch_id INTEGER NOT NULL DEFAULT 0;" ~
			"ALTER TABLE task_deps ADD COLUMN ordinal INTEGER NOT NULL DEFAULT 0;" ~
			"DELETE FROM task_deps " ~
			"WHERE NOT EXISTS (SELECT 1 FROM tasks WHERE tid = task_deps.parent_tid " ~
			"AND status NOT IN ('completed', 'failed')) " ~
			"OR NOT EXISTS (SELECT 1 FROM tasks WHERE tid = task_deps.child_tid);" ~
			"WITH ranked AS (" ~
			"SELECT parent_tid, child_tid, MIN(child_tid) OVER (PARTITION BY parent_tid) AS batch_id, " ~
			"ROW_NUMBER() OVER (PARTITION BY parent_tid ORDER BY child_tid) - 1 AS ordinal " ~
			"FROM task_deps) " ~
			"UPDATE task_deps AS dep SET batch_id = ranked.batch_id, ordinal = ranked.ordinal " ~
			"FROM ranked WHERE dep.parent_tid = ranked.parent_tid AND dep.child_tid = ranked.child_tid;",

			// Migration 25: rescan Codex and Copilot sessions hidden by stale metadata.
			"DELETE FROM session_meta_cache WHERE driver IN ('codex', 'copilot');",
			// Migration 26: creator of an independent user task.
			"ALTER TABLE tasks ADD COLUMN creator_tid INTEGER NOT NULL DEFAULT 0;",
			// Migration 27: persistent browser authentication sessions.
			"CREATE TABLE auth_sessions (" ~
			"token_hash TEXT PRIMARY KEY NOT NULL, credential_epoch TEXT NOT NULL, " ~
			"auth_method TEXT NOT NULL CHECK (auth_method IN ('password', 'login_link')), " ~
			"created_at INTEGER NOT NULL, last_seen_at INTEGER NOT NULL);",
			// Migration 28: preserve existing persistent cookies.
			"ALTER TABLE auth_sessions ADD COLUMN persistent INTEGER NOT NULL DEFAULT 1;",
			// Migration 29: identifying information for the sessions view.
			"ALTER TABLE auth_sessions ADD COLUMN id TEXT NOT NULL DEFAULT '';" ~
			"ALTER TABLE auth_sessions ADD COLUMN user_agent TEXT NOT NULL DEFAULT '';" ~
			"ALTER TABLE auth_sessions ADD COLUMN peer_address TEXT NOT NULL DEFAULT '';" ~
			"UPDATE auth_sessions SET id = lower(hex(randomblob(16)));" ~
			"CREATE UNIQUE INDEX auth_sessions_id ON auth_sessions(id);",
			// Migration 30: preserve recorded batch results through restart.
			"ALTER TABLE task_deps ADD COLUMN result TEXT;",
			// Migration 31: mark the outcome when it is yielded.
			"ALTER TABLE tasks ADD COLUMN yielded INTEGER NOT NULL DEFAULT 0;",
			// Migration 32: preserve answer reminder claims through restart.
			"ALTER TABLE questions ADD COLUMN reminded INTEGER NOT NULL DEFAULT 0;",
			// Migration 33: instance-specific task settings.
			"ALTER TABLE tasks ADD COLUMN overrides TEXT NOT NULL DEFAULT '{}';",
			// Migration 34: distinguish an accepted image-only submission from a draft.
			"ALTER TABLE tasks ADD COLUMN first_submission_accepted INTEGER NOT NULL DEFAULT 0;" ~
			"UPDATE tasks SET first_submission_accepted = 1 " ~
			"WHERE description != '' OR (COALESCE(agent_session_id, '') != '' " ~
			"AND status IN ('active', 'waiting', 'alive', 'completed'));",
			// Migration 35: workflow children already have an assigned first prompt.
			"UPDATE tasks SET first_submission_accepted = 1 " ~
			"WHERE relation_type IN ('subtask', 'continuation');",
			// Migration 36: persist the native identity of importable sessions.
			"ALTER TABLE tasks ADD COLUMN native_driver TEXT NOT NULL DEFAULT '';" ~
			"ALTER TABLE tasks ADD COLUMN native_profile_root TEXT NOT NULL DEFAULT '';" ~
			"DELETE FROM tasks WHERE status = 'importable';" ~
			"CREATE UNIQUE INDEX tasks_importable_session ON tasks(native_driver, native_profile_root, agent_session_id) WHERE status = 'importable';",
			// Migration 37: Claude rows cached first-message titles before native titles.
			"DELETE FROM session_meta_cache WHERE driver = 'claude';",
			// Migration 38: Copilot metadata now uses workspace titles and modification times.
			"DELETE FROM session_meta_cache WHERE driver = 'copilot';",
			// Migration 39: persist composer draft images and remove them with their task.
			"CREATE TABLE draft_images (" ~
				"seq INTEGER PRIMARY KEY AUTOINCREMENT, tid INTEGER NOT NULL, id TEXT NOT NULL, " ~
				"name TEXT NOT NULL, media_type TEXT NOT NULL, data BLOB NOT NULL, UNIQUE (tid, id));" ~
			"CREATE TRIGGER draft_images_task_delete AFTER DELETE ON tasks " ~
				"BEGIN DELETE FROM draft_images WHERE tid = OLD.tid; END;",
			// Migration 40: repair the task type default on databases created before it changed.
			"PRAGMA writable_schema = ON;" ~
			"UPDATE sqlite_master SET sql = replace(sql, " ~
				"'task_type TEXT NOT NULL DEFAULT ''conversation''', 'task_type TEXT NOT NULL DEFAULT ''blank''') " ~
				"WHERE type = 'table' AND name = 'tasks' " ~
				"AND instr(sql, 'task_type TEXT NOT NULL DEFAULT ''conversation''') > 0;" ~
			"PRAGMA writable_schema = OFF;" ~
			// Advance the schema version for other connections, then reload it on this one.
			"CREATE TABLE migration40_bump (x);" ~
			"DROP TABLE migration40_bump;" ~
			"PRAGMA writable_schema = RESET;" ~
			"UPDATE tasks SET task_type = 'blank' WHERE status = 'importable';",
			// Migration 41: durable identities for virtual tasks.
			"ALTER TABLE tasks ADD COLUMN resource_kind TEXT NOT NULL DEFAULT '';" ~
			"ALTER TABLE tasks ADD COLUMN resource_id TEXT NOT NULL DEFAULT '';" ~
			"ALTER TABLE tasks ADD COLUMN resource_tool_use_id TEXT NOT NULL DEFAULT '';" ~
			"CREATE UNIQUE INDEX tasks_resource ON tasks(parent_tid, resource_kind, resource_id) WHERE resource_kind != '';",

			// Migration 42: recognize child sessions when rebuilding the Codex cache.
			"ALTER TABLE session_meta_cache ADD COLUMN owner_session_id TEXT NOT NULL DEFAULT '';" ~
			"DELETE FROM session_meta_cache WHERE driver = 'codex';",

			// Migration 43: persist task pause across service restarts.
			"ALTER TABLE tasks ADD COLUMN paused INTEGER NOT NULL DEFAULT 0;",
			// Migration 44: Claude virtual tasks stored their discovery time as activity.
			// Reset to unknown; owner history discovery refills them from transcripts.
			"UPDATE tasks SET created_at = 0, last_active = 0 " ~
			"WHERE resource_kind IN ('claude_subagent', 'claude_pre_undo');",

			// Migration 45: persist WaitUntil condition waits with status invariants.
			"CREATE TABLE condition_waits (" ~
				"tid INTEGER PRIMARY KEY, " ~
				"description TEXT NOT NULL, command TEXT NOT NULL, " ~
				"interval_seconds INTEGER NOT NULL, timeout_seconds INTEGER, " ~
				"started_at INTEGER NOT NULL, last_check_at INTEGER, " ~
				"check_count INTEGER NOT NULL DEFAULT 0, " ~
				"consecutive_errors INTEGER NOT NULL DEFAULT 0, " ~
				"last_check TEXT NOT NULL DEFAULT '');" ~
			"CREATE TRIGGER condition_waits_task_delete AFTER DELETE ON tasks " ~
				"BEGIN DELETE FROM condition_waits WHERE tid = OLD.tid; END;" ~
			"CREATE TRIGGER condition_waits_sleep_end AFTER UPDATE OF status ON tasks " ~
				"WHEN OLD.status = 'sleeping' AND NEW.status != 'sleeping' " ~
				"BEGIN DELETE FROM condition_waits WHERE tid = NEW.tid; END;" ~
			"CREATE TRIGGER condition_waits_sleep_requires_row BEFORE UPDATE OF status ON tasks " ~
				"WHEN NEW.status = 'sleeping' AND OLD.status != 'sleeping' " ~
					"AND NOT EXISTS (SELECT 1 FROM condition_waits WHERE tid = NEW.tid) " ~
				"BEGIN SELECT RAISE(ABORT, 'sleeping task without condition wait'); END;",
			// Migration 46: persist the draft revision, sealed items and image ownership.
			"ALTER TABLE tasks ADD COLUMN draft_rev INTEGER NOT NULL DEFAULT 0;" ~
			"CREATE TABLE outbox_items (" ~
				"seq INTEGER PRIMARY KEY AUTOINCREMENT, tid INTEGER NOT NULL, id TEXT NOT NULL UNIQUE, text TEXT NOT NULL);" ~
			"ALTER TABLE draft_images ADD COLUMN item_seq INTEGER;" ~
			"CREATE TRIGGER outbox_items_task_delete AFTER DELETE ON tasks " ~
				"BEGIN DELETE FROM outbox_items WHERE tid = OLD.tid; END;",

			// Migration 47: older binaries cannot load the OpenCode resource kind.
			"",
			// Migration 48: keep the reason for a task failure separately from its output.
			"ALTER TABLE tasks ADD COLUMN failure_text TEXT NOT NULL DEFAULT '';",
			// Migration 49: condition waits whose command waits by itself.
			"ALTER TABLE condition_waits ADD COLUMN blocking INTEGER NOT NULL DEFAULT 0;",
			// Migration 50: plan usage observations and row metadata.
			"CREATE TABLE plan_usage_runs (" ~
				"id INTEGER PRIMARY KEY, account TEXT NOT NULL, row_id TEXT NOT NULL, origin INTEGER NOT NULL, " ~
				"first_observed_at INTEGER NOT NULL, last_observed_at INTEGER NOT NULL, " ~
				"utilization REAL, resets_at INTEGER, period_s INTEGER);" ~
			"CREATE INDEX plan_usage_runs_by_row ON plan_usage_runs (account, row_id, origin, last_observed_at);" ~
			"CREATE TABLE plan_usage_rows (account TEXT NOT NULL, row_id TEXT NOT NULL, label TEXT NOT NULL, " ~
				"models TEXT, measure_kind TEXT NOT NULL, period_s INTEGER, PRIMARY KEY (account, row_id)) WITHOUT ROWID;",
			// Migration 51: live and imported token totals and live stream watermarks.
			"CREATE TABLE token_usage_buckets (account TEXT NOT NULL, model TEXT NOT NULL, bucket INTEGER NOT NULL, " ~
				"origin INTEGER NOT NULL, input INTEGER NOT NULL, cache_read INTEGER NOT NULL, cache_write INTEGER NOT NULL, " ~
				"output INTEGER NOT NULL, reasoning INTEGER NOT NULL, PRIMARY KEY (account, bucket, model, origin)) WITHOUT ROWID;" ~
			"CREATE TABLE token_usage_watermarks (stream TEXT PRIMARY KEY, input INTEGER NOT NULL, " ~
				"cache_read INTEGER NOT NULL, cache_write INTEGER NOT NULL, output INTEGER NOT NULL, reasoning INTEGER NOT NULL) WITHOUT ROWID;",
			// Migration 52: nagged end gates are a space-separated list of string IDs.
			"ALTER TABLE tasks ADD COLUMN gates_nagged TEXT NOT NULL DEFAULT '';" ~
			"UPDATE tasks SET gates_nagged = TRIM(" ~
			"CASE WHEN yield_gates_nagged & 1 THEN 'outputs ' ELSE '' END || " ~
			"CASE WHEN yield_gates_nagged & 2 THEN 'disk-cleanup ' ELSE '' END || " ~
			"CASE WHEN yield_gates_nagged & 4 THEN 'worktree-branch' ELSE '' END);" ~
			"ALTER TABLE tasks DROP COLUMN yield_gates_nagged;",
		]);

		// In CI, disable durability to speed up tests. This trades crash-safety
		// for speed: synchronous=OFF skips fsync, journal_mode=MEMORY keeps the
		// rollback journal in RAM, temp_store=MEMORY keeps temp tables in RAM.
		if (durability == Durability.fast)
		{
			db.db.exec("PRAGMA synchronous = OFF;");
			db.db.exec("PRAGMA journal_mode = MEMORY;");
			db.db.exec("PRAGMA temp_store = MEMORY;");
		}
		else if (dbPath != ":memory:")
		{
			// Open and migrate the database before handling WAL pragma failures.
			db.db();
			auto context = "Could not enable SQLite WAL for " ~ dbPath;
			string mode;
			try
				mode = db.stmt!"PRAGMA journal_mode = WAL".iterate().selectValue!string;
			catch (Exception e)
				throw new Exception(context ~ ": " ~ e.msg, __FILE__, __LINE__, e);
			enforce(mode == "wal", context ~ ": journal mode is " ~ mode);
		}
	}

	void addTaskDep(int parentTid, int childTid, ulong batchId, size_t ordinal)
	{
		db.stmt!"INSERT INTO task_deps (parent_tid, child_tid, batch_id, ordinal) VALUES (?, ?, ?, ?)".exec(parentTid, childTid, batchId, ordinal);
	}

	void removeTaskBatch(ulong batchId)
	{
		db.stmt!"DELETE FROM task_deps WHERE batch_id = ?".exec(batchId);
	}

	void replaceTaskDepChild(ulong batchId, int oldTid, int newTid)
	{
		db.stmt!"UPDATE task_deps SET child_tid = ? WHERE batch_id = ? AND child_tid = ?".exec(newTid, batchId, oldTid);
	}

	void setTaskDepResult(ulong batchId, int childTid, string result)
	{
		db.stmt!"UPDATE task_deps SET result = ? WHERE batch_id = ? AND child_tid = ?".exec(result, batchId, childTid);
		if (db.db.changes != 1)
			assert(0, "Recorded result must have a persisted batch slot");
	}

	PersistedBatch[] loadTaskDeps()
	{
		PersistedBatch[] batches;
		foreach (int parentTid, int childTid, long batchId, string result;
			db.stmt!"SELECT parent_tid, child_tid, batch_id, COALESCE(result, '') FROM task_deps ORDER BY batch_id, ordinal".iterate())
		{
			if (!batches.length || batches[$ - 1].batchId != cast(ulong) batchId)
				batches ~= PersistedBatch(parentTid, cast(ulong) batchId);
			batches[$ - 1].childTids ~= childTid;
			batches[$ - 1].results ~= result;
		}
		return batches;
	}

	int insertQuestion(int askerTid, int answererTid, string text)
	{
		db.stmt!"INSERT INTO questions (asker_tid, answerer_tid, text) VALUES (?, ?, COALESCE(?, ''))".exec(askerTid, answererTid, text);
		return cast(int) db.db.lastInsertRowID;
	}

	void answerQuestion(int qid, string answer)
	{
		db.stmt!"UPDATE questions SET answer = COALESCE(?, '') WHERE qid = ?".exec(answer, qid);
	}

	void cancelQuestion(int qid)
	{
		db.stmt!"UPDATE questions SET cancelled = 1 WHERE qid = ?".exec(qid);
	}

	void remindQuestion(int qid)
	{
		db.stmt!"UPDATE questions SET reminded = 1 WHERE qid = ?".exec(qid);
	}

	void deleteQuestion(int qid)
	{
		db.stmt!"DELETE FROM questions WHERE qid = ?".exec(qid);
	}

	QuestionRecord[] loadQuestions()
	{
		QuestionRecord[] questions;
		foreach (int qid, int askerTid, int answererTid, string text, string answer,
			bool answered, bool cancelled, bool reminded;
			db.stmt!"SELECT qid, asker_tid, answerer_tid, text, COALESCE(answer, ''), answer IS NOT NULL, cancelled, reminded FROM questions ORDER BY qid".iterate())
			questions ~= QuestionRecord(qid, askerTid, answererTid, text, answer,
				answered ? QuestionState.answered
					: cancelled ? QuestionState.cancelled : QuestionState.open,
				false, reminded);
		return questions;
	}

	int createTask(string workspace = "", string projectPath = "", string agentName = "claude",
		string entryPoint = "", string draft = "")
	{
		import std.datetime : Clock;
		// tasks.agent_type stores the configured agent name from config.agents.
		auto createdAt = Clock.currStdTime;
		db.stmt!"INSERT INTO tasks (workspace, project_path, agent_type, created_at, last_active, entry_point, draft, draft_rev) VALUES (COALESCE(?, ''), COALESCE(?, ''), ?, ?, ?, COALESCE(?, ''), COALESCE(?, ''), ?)".exec(workspace, projectPath, agentName, createdAt, createdAt, entryPoint, draft, draft.length > 0);
		return cast(int) db.db.lastInsertRowID;
	}

	int createImportableTask(string projectPath, string agentName, string driver,
		string profileRoot, string sessionId, string title, long createdAt, long lastActive)
	{
		db.stmt!("INSERT INTO tasks (project_path, agent_type, native_driver, native_profile_root, " ~
			"agent_session_id, title, created_at, last_active, status) " ~
			"VALUES (COALESCE(?, ''), ?, ?, ?, ?, COALESCE(?, ''), ?, ?, 'importable')")
			.exec(projectPath, agentName, driver, profileRoot, sessionId, title, createdAt, lastActive);
		return cast(int) db.db.lastInsertRowID;
	}

	void updateImportableTask(int tid, string projectPath, string agentName, string title, long lastActive)
	{
		import std.exception : enforce;

		db.stmt!("UPDATE tasks SET project_path = COALESCE(?, ''), agent_type = ?, " ~
			"title = COALESCE(?, ''), last_active = ? WHERE tid = ? AND status = 'importable'")
			.exec(projectPath, agentName, title, lastActive, tid);
		enforce(db.db.changes == 1, "Importable metadata must belong to a persisted importable task");
	}

	struct ImportableIdentity
	{
		int tid;
		string driver;
		string profileRoot;
		string sessionId;
	}

	ImportableIdentity[] loadImportableIdentities()
	{
		ImportableIdentity[] identities;
		foreach (int tid, string driver, string profileRoot, string sessionId;
			db.stmt!"SELECT tid, native_driver, native_profile_root, agent_session_id FROM tasks WHERE status = 'importable'".iterate())
			identities ~= ImportableIdentity(tid, driver, profileRoot, sessionId);
		return identities;
	}

	int allocateResourceTask(int ownerTid, int parentTid, string kind, string id,
		string relationType, string title, string status, long createdAt, long lastActive, string toolUseId = null)
	{
		import cydo.protocol : TaskResourceKind;
		import std.exception : enforce;

		enforce(kind != TaskResourceKind.claude_subagent || toolUseId.length > 0,
			"Claude subagent requires its launch tool-use ID");

		db.stmt!("INSERT INTO tasks (parent_tid, resource_kind, resource_id, resource_tool_use_id, relation_type, title, status, "
			~ "workspace, project_path, agent_type, created_at, last_active) "
			~ "SELECT ?, ?, ?, ?, ?, ?, ?, workspace, project_path, agent_type, ?, ? FROM tasks WHERE tid = ? "
			~ "ON CONFLICT(parent_tid, resource_kind, resource_id) WHERE resource_kind != '' DO NOTHING")
			.exec(parentTid, kind, id, toolUseId.length ? toolUseId : "", relationType, title, status, createdAt, lastActive, ownerTid);
		foreach (int tid, string storedToolUseId;
			db.stmt!"SELECT tid, resource_tool_use_id FROM tasks WHERE parent_tid = ? AND resource_kind = ? AND resource_id = ?"
				.iterate(parentTid, kind, id))
		{
			enforce(storedToolUseId == toolUseId, "Virtual task launch tool-use ID changed");
			return tid;
		}
		assert(0, "Resource allocation did not produce a task row");
	}

	void setAgentSessionId(int tid, string agentSessionId)
	{
		db.stmt!"UPDATE tasks SET agent_session_id = ? WHERE tid = ?".exec(agentSessionId, tid);
	}

	void setOverrides(int tid, string json)
	{
		db.stmt!"UPDATE tasks SET overrides = ? WHERE tid = ?".exec(json, tid);
	}

	void setTitle(int tid, string title)
	{
		db.stmt!"UPDATE tasks SET title = COALESCE(?, '') WHERE tid = ?".exec(title, tid);
	}

	void setDescription(int tid, string description)
	{
		db.stmt!"UPDATE tasks SET description = COALESCE(?, '') WHERE tid = ?".exec(description, tid);
	}

	void recordFirstSubmission(int tid, string description)
	{
		db.stmt!"UPDATE tasks SET description = COALESCE(?, ''), first_submission_accepted = 1 WHERE tid = ?"
			.exec(description, tid);
	}

	void recordFirstSubmission(int tid, string description, string sessionId, string status)
	{
		db.stmt!"UPDATE tasks SET description = COALESCE(?, ''), first_submission_accepted = 1, status = ?, agent_session_id = COALESCE(?, agent_session_id) WHERE tid = ?"
			.exec(description, status, sessionId, tid);
	}

	void normalizeUnacceptedDraft(int tid, bool accepted, ref TaskStatus status, ref string sessionId)
	{
		if (accepted || status == TaskStatus.importable)
			return;
		if (sessionId.length)
		{
			setAgentSessionId(tid, null);
			sessionId = null;
		}
		if (status == TaskStatus.active || status == TaskStatus.alive || status == TaskStatus.waiting)
		{
			status = TaskStatus.pending;
			setStatus(tid, "pending");
		}
	}

	void setStatus(int tid, string status)
	{
		db.stmt!"UPDATE tasks SET status = ? WHERE tid = ?".exec(status, tid);
	}

	void setLifecycleStatus(int tid, string status, string resultText, string failureText)
	{
		if (status == "failed")
			db.stmt!"UPDATE tasks SET status = ?, result_text = ?, failure_text = COALESCE(?, '') WHERE tid = ?"
				.exec(status, resultText, failureText, tid);
		else
			db.stmt!"UPDATE tasks SET status = ?, failure_text = COALESCE(?, '') WHERE tid = ?".exec(status, failureText, tid);
	}

	void promoteImportableTask(int tid, string workspace)
	{
		db.stmt!("UPDATE tasks SET workspace = COALESCE(?, ''), status = 'completed', " ~
			"first_submission_accepted = 1, native_driver = '', native_profile_root = '' " ~
			"WHERE tid = ? AND status = 'importable'")
			.exec(workspace, tid);
	}

	void setTaskType(int tid, string taskType)
	{
		db.stmt!"UPDATE tasks SET task_type = ? WHERE tid = ?".exec(taskType, tid);
	}

	void setAssignmentTaskType(int tid, string taskType)
	{
		db.stmt!"UPDATE tasks SET task_type = ?, yielded = 0, result_text = '' WHERE tid = ?".exec(taskType, tid);
	}

	void setEntryPoint(int tid, string entryPoint)
	{
		db.stmt!"UPDATE tasks SET entry_point = COALESCE(?, '') WHERE tid = ?".exec(entryPoint, tid);
	}

	void setTaskSelection(int tid, string taskType, string entryPoint, string agentName, string overrides)
	{
		db.stmt!("UPDATE tasks SET task_type = ?, entry_point = COALESCE(?, ''), " ~
			"agent_type = ?, overrides = ? WHERE tid = ?")
			.exec(taskType, entryPoint, agentName, overrides, tid);
	}

	void setAgentName(int tid, string agentName)
	{
		db.stmt!"UPDATE tasks SET agent_type = ? WHERE tid = ?".exec(agentName, tid);
	}

	void setParentTid(int tid, int parentTid)
	{
		db.stmt!"UPDATE tasks SET parent_tid = ? WHERE tid = ?".exec(parentTid, tid);
	}

	void setRelationType(int tid, string relationType)
	{
		db.stmt!"UPDATE tasks SET relation_type = COALESCE(?, '') WHERE tid = ?".exec(relationType, tid);
	}

	void setWorktreeTid(int tid, int worktreeTid)
	{
		db.stmt!"UPDATE tasks SET worktree_tid = ? WHERE tid = ?".exec(worktreeTid, tid);
	}

	void setTaskStartHead(int tid, string sha)
	{
		db.stmt!"UPDATE tasks SET task_start_head = COALESCE(?, '') WHERE tid = ?".exec(sha, tid);
	}

	void setArchived(int tid, bool archived)
	{
		db.stmt!"UPDATE tasks SET archived = ? WHERE tid = ?".exec(archived ? 1 : 0, tid);
	}

	void setNeedsAttention(int tid, bool needsAttention)
	{
		db.stmt!"UPDATE tasks SET needs_attention = ? WHERE tid = ?".exec(needsAttention ? 1 : 0, tid);
	}

	void setYieldGatesNagged(int tid, NaggedGates nagged)
	{
		db.stmt!"UPDATE tasks SET gates_nagged = COALESCE(?, '') WHERE tid = ?".exec(nagged.ids.join(" "), tid);
	}

	void setCreatorTid(int tid, int creatorTid)
	{
		db.stmt!"UPDATE tasks SET creator_tid = ? WHERE tid = ?".exec(creatorTid, tid);
	}

	void setTaskPaused(int tid, bool paused)
	{
		db.stmt!"UPDATE tasks SET paused = ? WHERE tid = ?".exec(paused ? 1 : 0, tid);
	}

	struct TaskRow
	{
		int tid;
		string agentSessionId;
		string description;
		string taskType;
		int parentTid;
		string relationType;
		string workspace;
		string projectPath;
		int worktreeTid;
		string taskStartHead;
		string title;
		string status;
		string agentName;
		bool archived;
		string draft;
		string resultText;
		long createdAt;
		long lastActive;
		string entryPoint;
		bool needsAttention;
		NaggedGates naggedYieldGates;
		int creatorTid;
		bool yielded;
		string overrides;
		bool firstSubmissionAccepted;
		string resourceKind;
		string resourceId;
		string resourceToolUseId;
		bool paused;
		long draftRev;
		string failureText;
	}

	string[] loadTaskProjectPaths()
	{
		string[] paths;
		foreach (string projectPath; db.stmt!"SELECT DISTINCT project_path FROM tasks".iterate())
			paths ~= projectPath;
		return paths;
	}

	TaskRow[] loadTasks()
	{
		TaskRow[] result;
		foreach (int tid, string agentSessionId, string description, string taskType,
			int parentTid, string relationType, string workspace, string projectPath,
			int worktreeTid, string taskStartHead, string title, string status, string agentName, int archived, string draft,
			string resultText, long createdAt, long lastActive, string entryPoint, int needsAttention, string gatesNagged, int creatorTid, int yielded, string overrides, int firstSubmissionAccepted, string resourceKind, string resourceId, string resourceToolUseId, int paused, long draftRev, string failureText;
			db.stmt!"SELECT tid, COALESCE(agent_session_id,''), COALESCE(description,''), COALESCE(task_type,'blank'), COALESCE(parent_tid,0), COALESCE(relation_type,''), COALESCE(workspace,''), COALESCE(project_path,''), COALESCE(worktree_tid,0), COALESCE(task_start_head,''), COALESCE(title,''), COALESCE(status,'completed'), COALESCE(agent_type,'claude'), COALESCE(archived,0), COALESCE(draft,''), COALESCE(result_text,''), COALESCE(created_at,0), COALESCE(last_active,0), COALESCE(entry_point,''), COALESCE(needs_attention,0), gates_nagged, creator_tid, yielded, overrides, first_submission_accepted, resource_kind, resource_id, resource_tool_use_id, paused, draft_rev, failure_text FROM tasks".iterate())
		{
			// tasks.agent_type stores the configured agent name from config.agents.
			result ~= TaskRow(tid, agentSessionId, description, taskType, parentTid, relationType, workspace, projectPath, worktreeTid, taskStartHead, title, status, agentName, archived != 0, draft, resultText, createdAt, lastActive, entryPoint, needsAttention != 0, NaggedGates(gatesNagged.split), creatorTid, yielded != 0, overrides, firstSubmissionAccepted != 0, resourceKind, resourceId, resourceToolUseId, paused != 0, draftRev, failureText);
		}
		return result;
	}

	void normalizeProjectPaths(string function(string) normalize)
	{
		struct TaskPathRow
		{
			int tid;
			string projectPath;
		}
		TaskPathRow[] tasks;
		foreach (int tid, string projectPath;
			db.stmt!"SELECT tid, project_path FROM tasks".iterate())
			tasks ~= TaskPathRow(tid, projectPath);
		foreach (row; tasks)
		{
			auto normalized = normalize(row.projectPath);
			if (normalized != row.projectPath)
				db.stmt!"UPDATE tasks SET project_path = COALESCE(?, '') WHERE tid = ?"
					.exec(normalized, row.tid);
		}

		struct CachePathRow
		{
			string driverName;
			string profileRoot;
			string sessionId;
			string projectPath;
		}
		CachePathRow[] cacheRows;
		foreach (string driverName, string profileRoot, string sessionId, string projectPath;
			db.stmt!"SELECT driver, profile_root, session_id, project_path FROM session_meta_cache".iterate())
			cacheRows ~= CachePathRow(driverName, profileRoot, sessionId, projectPath);
		foreach (row; cacheRows)
		{
			auto normalized = normalize(row.projectPath);
			if (normalized != row.projectPath)
				db.stmt!"UPDATE session_meta_cache SET project_path = ? WHERE driver = ? AND profile_root = ? AND session_id = ?"
					.exec(normalized, row.driverName, row.profileRoot, row.sessionId);
		}
	}

	void writeDraft(int tid, string draft)
	{
		db.stmt!"UPDATE tasks SET draft = COALESCE(?, ''), draft_rev = draft_rev + 1 WHERE tid = ?".exec(draft, tid);
	}

	long addDraftImage(int tid, string id, string name, string mediaType, const(ubyte)[] data)
	{
		db.stmt!"INSERT INTO draft_images (tid, id, name, media_type, data) VALUES (?, ?, ?, ?, ?)"
			.exec(tid, id, name, mediaType, data);
		return db.db.lastInsertRowID;
	}

	long draftImageSequence()
	{
		foreach (long seq; db.stmt!"SELECT seq FROM sqlite_sequence WHERE name = 'draft_images'".iterate())
			return seq;
		return 0;
	}

	void removeDraftImages(int tid, const string[] ids)
	{
		foreach (id; ids)
			db.stmt!"DELETE FROM draft_images WHERE tid = ? AND id = ? AND item_seq IS NULL".exec(tid, id);
	}

	void transaction(scope void delegate() action)
	{
		db.db.exec("BEGIN IMMEDIATE");
		scope (failure) db.db.exec("ROLLBACK");
		action();
		db.db.exec("COMMIT");
	}

	Nullable!(long[5]) tokenUsageWatermark(string stream)
	{
		foreach (long input, long cacheRead, long cacheWrite, long output, long reasoning;
			db.stmt!("SELECT input, cache_read, cache_write, output, reasoning " ~
				"FROM token_usage_watermarks WHERE stream = coalesce(?, '')").iterate(stream))
			return Nullable!(long[5])([input, cacheRead, cacheWrite, output, reasoning]);
		return Nullable!(long[5]).init;
	}

	void setTokenUsageWatermark(string stream, long input, long cacheRead, long cacheWrite, long output, long reasoning)
	{
		db.stmt!("INSERT INTO token_usage_watermarks (stream, input, cache_read, cache_write, output, reasoning) " ~
			"VALUES (coalesce(?, ''), ?, ?, ?, ?, ?) ON CONFLICT (stream) DO UPDATE SET input = excluded.input, " ~
			"cache_read = excluded.cache_read, cache_write = excluded.cache_write, " ~
			"output = excluded.output, reasoning = excluded.reasoning").exec(stream, input, cacheRead, cacheWrite, output, reasoning);
	}

	void addLiveTokenUsage(string account, string model, long bucket, long input, long cacheRead, long cacheWrite,
		long output, long reasoning)
	{
		db.stmt!("INSERT INTO token_usage_buckets (account, model, bucket, origin, input, cache_read, cache_write, output, reasoning) " ~
			"VALUES (coalesce(?, ''), coalesce(?, ''), ?, 0, ?, ?, ?, ?, ?) ON CONFLICT (account, bucket, model, origin) DO UPDATE SET " ~
			"input = input + excluded.input, cache_read = cache_read + excluded.cache_read, cache_write = cache_write + excluded.cache_write, " ~
			"output = output + excluded.output, reasoning = reasoning + excluded.reasoning")
			.exec(account, model, bucket, input, cacheRead, cacheWrite, output, reasoning);
	}

	Nullable!PlanUsageRun latestLivePlanUsageRun(string account, string rowId)
	{
		foreach (long id, string rowIdResult, int origin, long first, long last,
			Nullable!double utilization, Nullable!long resetsAt, Nullable!long periodSeconds; db.stmt!(
			"SELECT id, row_id, origin, first_observed_at, last_observed_at, utilization, resets_at, period_s " ~
			"FROM plan_usage_runs WHERE account = ? AND row_id = ? AND origin = 0 " ~
			"ORDER BY last_observed_at DESC, id DESC LIMIT 1").iterate(account, rowId))
			return Nullable!PlanUsageRun(PlanUsageRun(id, rowIdResult, origin, first, last,
				utilization, resetsAt, periodSeconds));
		return Nullable!PlanUsageRun.init;
	}

	void extendPlanUsageRun(long id, long observedAt)
	{
		db.stmt!"UPDATE plan_usage_runs SET last_observed_at = ? WHERE id = ?".exec(observedAt, id);
	}

	void insertLivePlanUsageRun(string account, string rowId, long observedAt, Nullable!double utilization,
		Nullable!long resetsAt, Nullable!long periodSeconds)
	{
		auto stmt = db.stmt!("INSERT INTO plan_usage_runs " ~
			"(account, row_id, origin, first_observed_at, last_observed_at, utilization, resets_at, period_s) " ~
			"VALUES (?, ?, 0, ?, ?, ?, ?, ?)");
		stmt.bindAll(account, rowId, observedAt, observedAt);
		bindPlanUsageNullable(stmt, 5, utilization);
		bindPlanUsageNullable(stmt, 6, resetsAt);
		bindPlanUsageNullable(stmt, 7, periodSeconds);
		stmt.exec();
	}

	void upsertPlanUsageRow(string account, string rowId, string label, Nullable!string models,
		string measureKind, Nullable!long periodSeconds, bool complete)
	{
		auto stmt = db.stmt!("INSERT INTO plan_usage_rows (account, row_id, label, models, measure_kind, period_s) " ~
			"VALUES (?, ?, ?, ?, ?, ?) ON CONFLICT (account, row_id) DO UPDATE SET " ~
			"label = excluded.label, models = excluded.models, measure_kind = excluded.measure_kind, " ~
			"period_s = excluded.period_s WHERE ?");
		stmt.bindAll(account, rowId, label);
		bindPlanUsageNullable(stmt, 4, models);
		stmt.bind(5, measureKind);
		bindPlanUsageNullable(stmt, 6, periodSeconds);
		stmt.bind(7, cast(int) complete);
		stmt.exec();
	}

	PlanUsageRun[] listPlanUsageRuns(string account, long from, long to, bool includeContext = false)
	{
		PlanUsageRun[] runs;
		foreach (long id, string rowIdResult, int origin, long first, long last,
			Nullable!double utilization, Nullable!long resetsAt, Nullable!long periodSeconds; db.stmt!(
			"WITH selected(id) AS (" ~
				"SELECT id FROM plan_usage_runs WHERE account = ?1 AND last_observed_at >= ?2 " ~
					"AND first_observed_at <= ?3 AND (first_observed_at < ?3 OR NOT ?4) " ~
				"UNION ALL SELECT (SELECT id FROM plan_usage_runs WHERE account = ?1 AND row_id = rows.row_id " ~
					"AND last_observed_at < ?2 ORDER BY last_observed_at DESC, id DESC LIMIT 1) " ~
					"FROM plan_usage_rows AS rows WHERE account = ?1 AND ?4 " ~
				"UNION ALL SELECT (SELECT id FROM plan_usage_runs WHERE account = ?1 AND row_id = rows.row_id " ~
					"AND first_observed_at >= ?3 ORDER BY first_observed_at, id LIMIT 1) " ~
					"FROM plan_usage_rows AS rows WHERE account = ?1 AND ?4) " ~
			"SELECT id, row_id, origin, first_observed_at, last_observed_at, utilization, resets_at, period_s " ~
			"FROM plan_usage_runs WHERE id IN selected ORDER BY first_observed_at, id")
			.iterate(account, from, to, cast(int) includeContext))
			runs ~= PlanUsageRun(id, rowIdResult, origin, first, last, utilization, resetsAt, periodSeconds);
		return runs;
	}

	PlanUsageRun[] listPlanUsageEpisodeRuns(string account, long earliestReset, long to)
	{
		PlanUsageRun[] runs;
		foreach (long id, string rowId, int origin, long first, long last,
			Nullable!double utilization, Nullable!long resetsAt, Nullable!long periodSeconds;
			db.stmt!("SELECT id, row_id, origin, first_observed_at, last_observed_at, utilization, resets_at, period_s " ~
				"FROM plan_usage_runs WHERE account = ? AND resets_at > ? AND first_observed_at < ? " ~
				"AND utilization IS NOT NULL ORDER BY first_observed_at, id").iterate(account, earliestReset, to))
			runs ~= PlanUsageRun(id, rowId, origin, first, last, utilization, resetsAt, periodSeconds);
		return runs;
	}

	string[] usageHistoryAccounts()
	{
		string[] accounts;
		foreach (string account; db.stmt!("SELECT account FROM plan_usage_runs UNION " ~
			"SELECT account FROM token_usage_buckets ORDER BY account").iterate())
			accounts ~= account;
		return accounts;
	}

	struct PlanUsageRow
	{
		string id;
		string label;
		Nullable!string models;
		Nullable!long periodSeconds;
	}

	PlanUsageRow[] listPlanUsageRows(string account)
	{
		PlanUsageRow[] rows;
		foreach (string id, string label, Nullable!string models, Nullable!long periodSeconds;
			db.stmt!("SELECT row_id, label, models, period_s FROM plan_usage_rows " ~
				"WHERE account = ? ORDER BY row_id").iterate(account))
			rows ~= PlanUsageRow(id, label, models, periodSeconds);
		return rows;
	}

	struct AccountPlanUsageRow
	{
		string account;
		PlanUsageRow row;
	}

	AccountPlanUsageRow[] listAllPlanUsageRows()
	{
		AccountPlanUsageRow[] rows;
		foreach (string account, string id, string label, Nullable!string models, Nullable!long periodSeconds;
			db.stmt!("SELECT account, row_id, label, models, period_s FROM plan_usage_rows " ~
				"ORDER BY account, row_id").iterate())
			rows ~= AccountPlanUsageRow(account, PlanUsageRow(id, label, models, periodSeconds));
		return rows;
	}

	RawUsageTokenBucket[] listRawUsageTokenBuckets(string account, long from, long to)
	{
		RawUsageTokenBucket[] buckets;
		foreach (string model, long bucket, int origin, long input, long cacheRead, long cacheWrite, long output;
			db.stmt!("SELECT model, bucket, origin, input, cache_read, cache_write, output " ~
				"FROM token_usage_buckets WHERE account = ? AND bucket >= ? AND bucket < ? ORDER BY bucket")
				.iterate(account, from, to))
			buckets ~= RawUsageTokenBucket(bucket + 150, origin != 0,
				UsageCapacityTokens(model, input, cacheRead, cacheWrite, output));
		return buckets;
	}

	struct UsageTokenBucket
	{
		string model;
		long index;
		long[5] counts;
	}

	UsageTokenBucket[] listUsageTokenBuckets(string account, long from, long to, long step)
	{
		UsageTokenBucket[] buckets;
		foreach (string model, long index, long input, long cacheRead, long cacheWrite, long output, long reasoning;
			db.stmt!("SELECT model, (bucket - ?) / ? AS bucket_index, SUM(input), SUM(cache_read), " ~
				"SUM(cache_write), SUM(output), SUM(reasoning) FROM token_usage_buckets " ~
				"WHERE account = ? AND bucket >= ? AND bucket < ? " ~
				"GROUP BY model, bucket_index ORDER BY model, bucket_index").iterate(from, step, account, from, to))
			buckets ~= UsageTokenBucket(model, index, [input, cacheRead, cacheWrite, output, reasoning]);
		return buckets;
	}

	bool hasOutboxItem(string id)
	{
		foreach (int present; db.stmt!"SELECT 1 FROM outbox_items WHERE id = ?".iterate(id))
			return true;
		return false;
	}

	long insertOutboxItem(int tid, string id, string text)
	{
		db.stmt!"INSERT INTO outbox_items (tid, id, text) VALUES (?, ?, COALESCE(?, ''))"
			.exec(tid, id, text);
		return db.db.lastInsertRowID;
	}

	void sealDraftImage(int tid, string id, long itemSeq)
	{
		db.stmt!"UPDATE draft_images SET item_seq = ? WHERE tid = ? AND id = ? AND item_seq IS NULL"
			.exec(itemSeq, tid, id);
	}

	void deleteOutboxItem(long seq)
	{
		db.stmt!"DELETE FROM outbox_items WHERE seq = ?".exec(seq);
	}

	void consumeOutboxItem(long seq)
	{
		transaction({
			db.stmt!"DELETE FROM draft_images WHERE item_seq = ?".exec(seq);
			deleteOutboxItem(seq);
		});
	}

	void returnOutboxItem(long seq)
	{
		db.stmt!"UPDATE draft_images SET item_seq = NULL WHERE item_seq = ?".exec(seq);
		deleteOutboxItem(seq);
	}

	OutboxItem[][int] loadOutbox()
	{
		DraftImage[][long] imagesByItem;
		foreach (long itemSeq, string id, string name, string mediaType;
			db.stmt!"SELECT item_seq, id, name, media_type FROM draft_images WHERE item_seq IS NOT NULL ORDER BY seq".iterate())
			imagesByItem[itemSeq] ~= DraftImage(id, name, mediaType);

		OutboxItem[][int] items;
		foreach (int tid, long seq, string id, string text;
			db.stmt!"SELECT tid, seq, id, text FROM outbox_items ORDER BY seq".iterate())
			items[tid] ~= OutboxItem(id, text, imagesByItem.get(seq, null), seq);
		return items;
	}

	DraftImage[] loadComposerImages(int tid)
	{
		DraftImage[] images;
		foreach (string id, string name, string mediaType;
			db.stmt!"SELECT id, name, media_type FROM draft_images WHERE tid = ? AND item_seq IS NULL ORDER BY seq".iterate(tid))
			images ~= DraftImage(id, name, mediaType);
		return images;
	}

	bool hasDraftImage(int tid, string id)
	{
		foreach (int present; db.stmt!"SELECT 1 FROM draft_images WHERE tid = ? AND id = ?".iterate(tid, id))
			return true;
		return false;
	}

	struct StoredDraftImage
	{
		DraftImage meta;
		ubyte[] data;
	}

	auto loadDraftImage(int tid, string id)
	{
		import std.typecons : Nullable, nullable;

		enum query = "SELECT name, media_type, data FROM draft_images WHERE tid = ? AND id = ?";
		Nullable!StoredDraftImage image;
		foreach (string name, string mediaType, ubyte[] data;
			db.stmt!query.iterate(tid, id))
			image = nullable(StoredDraftImage(DraftImage(id, name, mediaType), data));
		return image;
	}

	DraftImage[][int] loadDraftImageMetadata()
	{
		DraftImage[][int] images;
		foreach (int tid, string id, string name, string mediaType;
			db.stmt!"SELECT tid, id, name, media_type FROM draft_images WHERE item_seq IS NULL ORDER BY tid, seq".iterate())
			images[tid] ~= DraftImage(id, name, mediaType);
		return images;
	}

	struct DeletedTaskDraft
	{
		string status;
		string draft;
	}

	auto deleteTask(int tid)
	{
		import std.typecons : Nullable, nullable;

		import std.exception : enforce;

		foreach (int childTid; db.stmt!"SELECT tid FROM tasks WHERE parent_tid = ? AND resource_kind != '' LIMIT 1"
			.iterate(tid))
			enforce(false, "Task has virtual children");
		db.stmt!"DELETE FROM task_deps WHERE parent_tid = ? OR child_tid = ?".exec(tid, tid);
		db.stmt!"DELETE FROM questions WHERE asker_tid = ? OR answerer_tid = ?".exec(tid, tid);
		Nullable!DeletedTaskDraft deleted;
		foreach (string status, string draft;
			db.stmt!"DELETE FROM tasks WHERE tid = ? RETURNING COALESCE(status, 'completed'), draft".iterate(tid))
			deleted = nullable(DeletedTaskDraft(status, draft));
		return deleted;
	}

	void setYieldedOutcome(int tid, string resultText)
	{
		db.stmt!"UPDATE tasks SET result_text = ?, yielded = 1 WHERE tid = ?".exec(resultText, tid);
		if (db.db.changes != 1)
			assert(0, "Yielded outcome must belong to a persisted task");
	}

	void setFailureText(int tid, string failureText)
	{
		db.stmt!"UPDATE tasks SET failure_text = COALESCE(?, '') WHERE tid = ?".exec(failureText, tid);
	}

	void setResultText(int tid, string resultText)
	{
		db.stmt!"UPDATE tasks SET result_text = ? WHERE tid = ?".exec(resultText, tid);
	}

	void setLastActive(int tid, long lastActive)
	{
		db.stmt!"UPDATE tasks SET last_active = ? WHERE tid = ?".exec(lastActive, tid);
	}

	void setCreatedAt(int tid, long createdAt)
	{
		db.stmt!"UPDATE tasks SET created_at = ? WHERE tid = ?".exec(createdAt, tid);
	}

	struct CacheRow
	{
		string driverName;
		string profileRoot;
		string sessionId;
		long mtime;
		string projectPath;
		string title;
		bool hasMessages;
		string ownerSessionId;
	}

	CacheRow[] loadSessionMetaCache()
	{
		CacheRow[] result;
		foreach (string driverName, string profileRoot, string sessionId, long mtime, string projectPath, string title, int hasMessages, string ownerSessionId;
			db.stmt!"SELECT driver, profile_root, session_id, mtime, project_path, title, has_messages, owner_session_id FROM session_meta_cache".iterate())
		{
			result ~= CacheRow(driverName, profileRoot, sessionId, mtime, projectPath,
				title, hasMessages != 0, ownerSessionId);
		}
		return result;
	}

	void upsertSessionMetaCache(string driverName, string profileRoot,
		string sessionId, long mtime, string projectPath, string title,
		bool hasMessages, string ownerSessionId = "")
	{
		db.stmt!"INSERT OR REPLACE INTO session_meta_cache (driver, profile_root, session_id, mtime, project_path, title, has_messages, owner_session_id) VALUES (?, ?, ?, ?, ?, ?, ?, ?)"
			.exec(driverName, profileRoot, sessionId, mtime, projectPath, title,
				hasMessages ? 1 : 0, ownerSessionId);
	}

	void deleteSessionMetaCacheEntry(string driverName, string profileRoot,
		string sessionId)
	{
		db.stmt!"DELETE FROM session_meta_cache WHERE driver = ? AND profile_root = ? AND session_id = ?"
			.exec(driverName, profileRoot, sessionId);
	}

	void deleteSessionMetaCacheGroup(string driverName, string profileRoot)
	{
		db.stmt!"DELETE FROM session_meta_cache WHERE driver = ? AND profile_root = ?"
			.exec(driverName, profileRoot);
	}

	struct ConditionWaitRow
	{
		int tid;
		string description;
		string command;
		long intervalSeconds;
		Nullable!long timeoutSeconds;
		long startedAt;
		Nullable!long lastCheckAt;
		long checkCount;
		long consecutiveErrors;
		string lastCheckJson;
		bool blocking;
	}

	void insertConditionWait(int tid, string description, string command,
		long intervalSeconds, Nullable!long timeoutSeconds, long startedAt, bool blocking)
	{
		if (timeoutSeconds.isNull)
			db.stmt!"INSERT INTO condition_waits (tid, description, command, interval_seconds, timeout_seconds, started_at, blocking) VALUES (?, ?, ?, ?, NULL, ?, ?)"
				.exec(tid, description, command, intervalSeconds, startedAt, blocking);
		else
			db.stmt!"INSERT INTO condition_waits (tid, description, command, interval_seconds, timeout_seconds, started_at, blocking) VALUES (?, ?, ?, ?, ?, ?, ?)"
				.exec(tid, description, command, intervalSeconds, timeoutSeconds.get, startedAt, blocking);
	}

	void recordConditionCheck(int tid, long lastCheckAt, long checkCount,
		long consecutiveErrors, string lastCheckJson)
	{
		db.stmt!"UPDATE condition_waits SET last_check_at = ?, check_count = ?, consecutive_errors = ?, last_check = ? WHERE tid = ?"
			.exec(lastCheckAt, checkCount, consecutiveErrors, lastCheckJson, tid);
	}

	ConditionWaitRow[] loadConditionWaits()
	{
		ConditionWaitRow[] result;
		foreach (int tid, string description, string command, long intervalSeconds,
			Nullable!long timeoutSeconds, long startedAt, Nullable!long lastCheckAt,
			long checkCount, long consecutiveErrors, string lastCheckJson, bool blocking;
			db.stmt!"SELECT tid, description, command, interval_seconds, timeout_seconds, started_at, last_check_at, check_count, consecutive_errors, last_check, blocking FROM condition_waits ORDER BY tid".iterate())
		{
			result ~= ConditionWaitRow(tid, description, command, intervalSeconds,
				timeoutSeconds, startedAt, lastCheckAt, checkCount, consecutiveErrors, lastCheckJson, blocking);
		}
		return result;
	}
}

version (unittest)
private void dropPlanUsageSchema(ref Persistence persistence)
{
	persistence.db.db.exec("DROP TABLE token_usage_buckets; DROP TABLE token_usage_watermarks;" ~
		"DROP INDEX plan_usage_runs_by_row; DROP TABLE plan_usage_runs; DROP TABLE plan_usage_rows;");
}

version (unittest)
private void restoreYieldGateMask(ref Persistence persistence)
{
	persistence.db.db.exec("ALTER TABLE tasks ADD COLUMN yield_gates_nagged INTEGER NOT NULL DEFAULT 0;" ~
		"ALTER TABLE tasks DROP COLUMN gates_nagged;");
}

version (unittest)
private void removeOutboxSchema(ref Persistence persistence)
{
	restoreYieldGateMask(persistence);
	dropPlanUsageSchema(persistence);
	persistence.db.db.exec("DROP TRIGGER outbox_items_task_delete;" ~
		"DROP TABLE outbox_items;" ~
		"ALTER TABLE tasks DROP COLUMN draft_rev;" ~
		"ALTER TABLE tasks DROP COLUMN failure_text;");
	foreach (int present; persistence.db.stmt!"SELECT 1 FROM sqlite_master WHERE name = 'condition_waits'".iterate())
		persistence.db.db.exec("ALTER TABLE condition_waits DROP COLUMN blocking;");
	foreach (int present; persistence.db.stmt!"SELECT 1 FROM sqlite_master WHERE name = 'draft_images'".iterate())
		persistence.db.db.exec("ALTER TABLE draft_images DROP COLUMN item_seq;");
}

version (unittest)
private void removeVirtualTaskSchema(ref Persistence persistence)
{
	removeOutboxSchema(persistence);
	persistence.db.db.exec("DROP TRIGGER condition_waits_task_delete;" ~
		"DROP TRIGGER condition_waits_sleep_end;" ~
		"DROP TRIGGER condition_waits_sleep_requires_row;" ~
		"DROP TABLE condition_waits;" ~
		"DROP INDEX tasks_resource;" ~
		"ALTER TABLE tasks DROP COLUMN resource_kind;" ~
		"ALTER TABLE tasks DROP COLUMN resource_id;" ~
		"ALTER TABLE tasks DROP COLUMN resource_tool_use_id;" ~
		"ALTER TABLE session_meta_cache DROP COLUMN owner_session_id;" ~
		"ALTER TABLE tasks DROP COLUMN paused;");
}

unittest
{
	import cydo.foundation.platform.path : bestEffortProjectPathIdentity, canonicalProjectPath;
	import std.file : exists, mkdirRecurse, rmdirRecurse, symlink, write;
	import std.path : absolutePath, buildNormalizedPath, buildPath;

	auto scratch = TestDir("db");
	auto root = buildPath(scratch.path, "cydo-persistence-project-path-unittest");
	scope (exit)
		if (exists(root))
			rmdirRecurse(root);

	auto project = buildPath(root, "project");
	auto projectLink = buildPath(root, "project-link");
	auto missing = buildPath(root, "missing", "project");
	auto regularFile = buildPath(root, "file");
	mkdirRecurse(project);
	symlink(project, projectLink);
	write(regularFile, "file");

	auto persistence = Persistence(buildPath(root, "cydo.db"), Durability.fast);
	auto firstTid = persistence.createTask("", projectLink);
	auto secondTid = persistence.createTask("", projectLink);
	auto forkTid = createForkTask(persistence, firstTid, "fork-session",
		canonicalProjectPath(project), "", "parent");
	auto fileTid = persistence.createTask("", regularFile);
	persistence.upsertSessionMetaCache("claude", "/profiles/one", "symlink-session", 1,
		projectLink, "", true);
	persistence.upsertSessionMetaCache("claude", "/profiles/one", "missing-session", 1,
		missing, "", true);
	persistence.upsertSessionMetaCache("claude", "/profiles/one", "file-session", 1,
		regularFile, "", true);

	persistence.normalizeProjectPaths(&bestEffortProjectPathIdentity);
	auto canonical = canonicalProjectPath(project);
	auto tasks = persistence.loadTasks();
	assert(tasks.length == 4);
	assert(tasks[0].tid == firstTid && tasks[0].projectPath == canonical);
	assert(tasks[1].tid == secondTid && tasks[1].projectPath == canonical);
	assert(tasks[2].tid == forkTid && tasks[2].projectPath == canonical);
	assert(tasks[3].tid == fileTid && tasks[3].projectPath == buildNormalizedPath(absolutePath(regularFile)));
	auto cacheRows = persistence.loadSessionMetaCache();
	assert(cacheRows.length == 3);
	assert(cacheRows[0].projectPath == canonical);
	assert(cacheRows[1].projectPath == buildNormalizedPath(absolutePath(missing)));
	assert(cacheRows[2].projectPath == buildNormalizedPath(absolutePath(regularFile)));

	persistence.normalizeProjectPaths(&bestEffortProjectPathIdentity);
	tasks = persistence.loadTasks();
	cacheRows = persistence.loadSessionMetaCache();
	assert(tasks.length == 4 && tasks[0].tid == firstTid && tasks[1].tid == secondTid && tasks[2].tid == forkTid && tasks[3].tid == fileTid);
	assert(tasks[2].projectPath == canonical);
	assert(cacheRows[0].projectPath == canonical);
	assert(cacheRows[1].projectPath == buildNormalizedPath(absolutePath(missing)));
	assert(cacheRows[2].projectPath == buildNormalizedPath(absolutePath(regularFile)));
}

/// Result from loadTaskHistory: translated events plus parallel raw sources.
enum noSourceLine = 0;

struct LoadedHistory
{
	DataVec history;
	string[] rawSource;
	int[] sourceLine;
}

/// A virtual parent uses its owner as the source of inherited overrides.
int createForkTask(ref Persistence persistence, int sourceTid, string agentSessionId,
	string projectPath, string workspace, string title,
	string description = "", string taskType = "", string agentName = "claude",
	int settingsTid = -1, string draft = "")
{
	import std.datetime : Clock;
	auto forkTitle = title.length > 0 ? title ~ " (fork)" : "(fork)";
	persistence.db.stmt!"INSERT INTO tasks (agent_session_id, title, workspace, project_path, parent_tid, relation_type, status, description, task_type, agent_type, created_at, last_active, overrides, first_submission_accepted, draft, draft_rev) VALUES (?, ?, COALESCE(?, ''), COALESCE(?, ''), ?, ?, ?, COALESCE(?, ''), ?, ?, ?, ?, (SELECT overrides FROM tasks WHERE tid = ?), 1, COALESCE(?, ''), ?)"
		.exec(agentSessionId, forkTitle, workspace, projectPath, sourceTid, "fork", "completed",
			description, taskType.length > 0 ? taskType : "blank", agentName,
			Clock.currStdTime, Clock.currStdTime, settingsTid == -1 ? sourceTid : settingsTid, draft, draft.length > 0);
	return cast(int) persistence.db.db.lastInsertRowID;
}

unittest
{
	import std.file : exists, remove, tempDir;
	import std.path : buildPath;

	auto scratch = TestDir("db");
	auto dbPath = buildPath(scratch.path, "cydo-task-start-head-round-trip.sqlite");
	scope(exit) if (exists(dbPath)) remove(dbPath);

	auto persistence = Persistence(dbPath, Durability.fast);
	auto tid = persistence.createTask();
	persistence.setTaskStartHead(tid, "7f3a9c2");
	auto rows = persistence.loadTasks();

	assert(rows.length == 1);
	assert(rows[0].taskStartHead == "7f3a9c2");
}

unittest
{
	import std.file : exists, remove, tempDir;
	import std.path : buildPath;

	auto scratch = TestDir("db");
	auto dbPath = buildPath(scratch.path, "cydo-task-start-head-migration.sqlite");
	scope(exit) if (exists(dbPath)) remove(dbPath);

	{
		auto legacy = Database(dbPath);
		legacy.db.exec("CREATE TABLE tasks (" ~
			"tid INTEGER PRIMARY KEY AUTOINCREMENT, agent_session_id TEXT, " ~
			"description TEXT NOT NULL DEFAULT '', task_type TEXT NOT NULL DEFAULT 'blank', " ~
			"parent_tid INTEGER, relation_type TEXT NOT NULL DEFAULT '', " ~
			"workspace TEXT NOT NULL DEFAULT '', project_path TEXT NOT NULL DEFAULT '', " ~
			"title TEXT NOT NULL DEFAULT '', status TEXT NOT NULL DEFAULT 'pending', " ~
			"worktree_path TEXT NOT NULL DEFAULT '', has_worktree INTEGER NOT NULL DEFAULT 0, " ~
			"agent_type TEXT NOT NULL DEFAULT 'claude', archived INTEGER NOT NULL DEFAULT 0, " ~
			"draft TEXT NOT NULL DEFAULT '', result_text TEXT DEFAULT '', created_at INTEGER, " ~
			"last_active INTEGER, worktree_tid INTEGER NOT NULL DEFAULT 0, " ~
			"entry_point TEXT NOT NULL DEFAULT '');"
		);
		legacy.db.exec("CREATE TABLE session_meta_cache (" ~
			"agent_type TEXT NOT NULL, session_id TEXT NOT NULL, mtime INTEGER NOT NULL, " ~
			"project_path TEXT NOT NULL DEFAULT '', title TEXT NOT NULL DEFAULT '', " ~
			"has_messages INTEGER NOT NULL DEFAULT 1, PRIMARY KEY (agent_type, session_id));"
		);
		legacy.db.exec("INSERT INTO tasks (tid, workspace, project_path) VALUES (1, 'ws', 'project');");
		legacy.db.exec("CREATE TABLE task_deps (" ~
			"parent_tid INTEGER NOT NULL, child_tid INTEGER NOT NULL, " ~
			"PRIMARY KEY (parent_tid, child_tid));");
		legacy.db.exec("PRAGMA user_version = 18;");
	}

	auto persistence = Persistence(dbPath, Durability.fast);
	auto rows = persistence.loadTasks();

	assert(rows.length == 1);
	assert(rows[0].taskStartHead == "");
}

unittest
{
	import std.file : exists, remove, tempDir;
	import std.path : buildPath;

	auto scratch = TestDir("db");
	auto dbPath = buildPath(scratch.path, "cydo-profile-cache-migration.sqlite");
	scope(exit) if (exists(dbPath)) remove(dbPath);

	{
		auto legacy = Database(dbPath);
		legacy.db.exec("CREATE TABLE tasks (" ~
			"tid INTEGER PRIMARY KEY AUTOINCREMENT, agent_session_id TEXT, " ~
			"description TEXT NOT NULL DEFAULT '', task_type TEXT NOT NULL DEFAULT 'blank', " ~
			"parent_tid INTEGER, relation_type TEXT NOT NULL DEFAULT '', " ~
			"workspace TEXT NOT NULL DEFAULT '', project_path TEXT NOT NULL DEFAULT '', " ~
			"title TEXT NOT NULL DEFAULT '', status TEXT NOT NULL DEFAULT 'pending', " ~
			"worktree_path TEXT NOT NULL DEFAULT '', has_worktree INTEGER NOT NULL DEFAULT 0, " ~
			"agent_type TEXT NOT NULL DEFAULT 'claude', archived INTEGER NOT NULL DEFAULT 0, " ~
			"draft TEXT NOT NULL DEFAULT '', result_text TEXT DEFAULT '', created_at INTEGER, " ~
			"last_active INTEGER, worktree_tid INTEGER NOT NULL DEFAULT 0, " ~
			"entry_point TEXT NOT NULL DEFAULT '', needs_attention INTEGER NOT NULL DEFAULT 0, " ~
			"task_start_head TEXT NOT NULL DEFAULT '');"
		);
		legacy.db.exec("CREATE TABLE session_meta_cache (" ~
			"agent_type TEXT NOT NULL, session_id TEXT NOT NULL, mtime INTEGER NOT NULL, " ~
			"project_path TEXT NOT NULL DEFAULT '', title TEXT NOT NULL DEFAULT '', " ~
			"has_messages INTEGER NOT NULL DEFAULT 1, PRIMARY KEY (agent_type, session_id));"
		);
		legacy.db.exec("INSERT INTO tasks (tid, workspace, project_path, status) " ~
			"VALUES (1, 'existing-workspace', 'project', 'completed');"
		);
		legacy.db.exec("INSERT INTO session_meta_cache " ~
			"(agent_type, session_id, mtime, project_path, title, has_messages) " ~
			"VALUES ('claude', 'ambiguous-id', 1, 'project', 'old cache row', 1);"
		);
		legacy.db.exec("CREATE TABLE task_deps (" ~
			"parent_tid INTEGER NOT NULL, child_tid INTEGER NOT NULL, " ~
			"PRIMARY KEY (parent_tid, child_tid));");
		legacy.db.exec("PRAGMA user_version = 21;");
	}

	auto persistence = Persistence(dbPath, Durability.fast);
	int userVersion;
	foreach (int value; persistence.db.stmt!"PRAGMA user_version".iterate())
		userVersion = value;
	assert(userVersion == 53);

	auto rows = persistence.loadTasks();
	assert(rows.length == 1);
	assert(rows[0].workspace == "existing-workspace");
	assert(rows[0].projectPath == "project");
	assert(rows[0].status == "completed");
	assert(rows[0].naggedYieldGates.ids.length == 0);
	foreach (ids; [
		[], ["outputs"], ["disk-cleanup"], ["outputs", "disk-cleanup"],
		["worktree-branch"], ["outputs", "worktree-branch"],
		["disk-cleanup", "worktree-branch"],
		["outputs", "disk-cleanup", "worktree-branch"],
	])
	{
		persistence.setYieldGatesNagged(1, NaggedGates(ids));
		assert(Persistence(dbPath, Durability.fast).loadTasks()[0].naggedYieldGates.ids == ids);
	}
	persistence.setYieldGatesNagged(1, NaggedGates(null));
	assert(persistence.loadSessionMetaCache().length == 0,
		"ambiguous pre-profile cache rows must be discarded");

	string[] taskColumns;
	foreach (int index, string name;
		persistence.db.stmt!"PRAGMA table_info(tasks)".iterate())
		taskColumns ~= name;
	assert(taskColumns == [
		"tid", "agent_session_id", "description", "task_type", "parent_tid",
		"relation_type", "workspace", "project_path", "title", "status",
		"worktree_path", "has_worktree", "agent_type", "archived", "draft",
		"result_text", "created_at", "last_active", "worktree_tid", "entry_point",
		"needs_attention", "task_start_head", "creator_tid", "yielded", "overrides",
		"first_submission_accepted", "native_driver", "native_profile_root",
		"resource_kind", "resource_id", "resource_tool_use_id", "paused", "draft_rev", "failure_text",
		"gates_nagged",
	]);

	persistence.upsertSessionMetaCache("claude", "/profiles/one", "same-id", 1,
		"project-one", "one", true);
	persistence.upsertSessionMetaCache("claude", "/profiles/two", "same-id", 2,
		"project-two", "two", true);
	persistence.upsertSessionMetaCache("codex", "/profiles/one", "same-id", 3,
		"project-three", "three", true);
	assert(persistence.loadSessionMetaCache().length == 3);
	persistence.deleteSessionMetaCacheEntry("claude", "/profiles/one", "same-id");
	auto cacheRows = persistence.loadSessionMetaCache();
	assert(cacheRows.length == 2);
	bool hasClaudeProfileTwo;
	bool hasCodexProfileOne;
	foreach (row; cacheRows)
	{
		hasClaudeProfileTwo |= row.driverName == "claude" && row.profileRoot == "/profiles/two";
		hasCodexProfileOne |= row.driverName == "codex" && row.profileRoot == "/profiles/one";
	}
	assert(hasClaudeProfileTwo && hasCodexProfileOne);
	persistence.deleteSessionMetaCacheGroup("claude", "/profiles/two");
	cacheRows = persistence.loadSessionMetaCache();
	assert(cacheRows.length == 1);
	assert(cacheRows[0].driverName == "codex" && cacheRows[0].profileRoot == "/profiles/one");

	auto importableTid = persistence.createImportableTask("project", "test", "codex",
		"/profile", "session", "Offer", 12, 34);
	persistence.promoteImportableTask(importableTid, "selected-workspace");
	auto pendingTid = persistence.createTask("old-workspace", "project");
	persistence.promoteImportableTask(pendingTid, "new-workspace");
	rows = persistence.loadTasks();
	bool promoted;
	bool pendingUnchanged;
	foreach (row; rows)
	{
		if (row.tid == importableTid)
			promoted = row.workspace == "selected-workspace" && row.status == "completed";
		if (row.tid == pendingTid)
			pendingUnchanged = row.workspace == "old-workspace" && row.status == "pending";
	}
	assert(promoted);
	assert(pendingUnchanged);
	assertEmptyTaskText!"native_driver"(persistence, importableTid);
	assertEmptyTaskText!"native_profile_root"(persistence, importableTid);
	assert(persistence.loadImportableIdentities().length == 0);
}

unittest
{
	import std.file : exists, remove, tempDir;
	import std.path : buildPath;

	auto scratch = TestDir("db");
	auto dbPath = buildPath(scratch.path, "cydo-claude-cache-migration.sqlite");
	scope (exit) remove(dbPath);

	{
		auto legacy = Database(dbPath);
		legacy.db.exec(sessionMetaCacheSchema);
		legacy.db.exec("INSERT INTO session_meta_cache VALUES " ~
			"('claude', '/profiles/one', 'same-id', 1, '/guessed', 'Claude session', 1), " ~
			"('other', '/profiles/one', 'same-id', 2, '/recorded', 'Other session', 1);"
		);
		// Later migrations alter the tasks and task_deps tables.
		legacy.db.exec("CREATE TABLE tasks (tid INTEGER PRIMARY KEY, status TEXT NOT NULL, task_type TEXT NOT NULL DEFAULT 'blank', " ~
			"description TEXT NOT NULL DEFAULT '', agent_session_id TEXT, relation_type TEXT NOT NULL DEFAULT '', parent_tid INTEGER, " ~
			"created_at INTEGER, last_active INTEGER);");
		legacy.db.exec("CREATE TABLE task_deps (parent_tid INTEGER, child_tid INTEGER);");
		legacy.db.exec("PRAGMA user_version = 22;");
	}

	auto persistence = Persistence(dbPath, Durability.fast);
	int userVersion;
	foreach (int value; persistence.db.stmt!"PRAGMA user_version".iterate())
		userVersion = value;
	assert(userVersion == 53);

	auto rows = persistence.loadSessionMetaCache();
	assert(rows == [Persistence.CacheRow("other", "/profiles/one", "same-id", 2,
		"/recorded", "Other session", true)]);
}

unittest
{
	import std.file : exists, remove, tempDir;
	import std.path : buildPath;
	import std.uuid : randomUUID;

	auto scratch = TestDir("db");
	auto dbPath = buildPath(scratch.path, "cydo-session-meta-cache.sqlite");
	scope (exit)
		if (exists(dbPath))
			remove(dbPath);
	{
		auto legacy = Persistence(dbPath, Durability.fast);
		removeVirtualTaskSchema(legacy);
		legacy.db.db.exec("INSERT INTO session_meta_cache VALUES " ~
			"('codex', '/profiles/one', 'same-id', 1, '/workspace', 'Stale Codex title', 0), " ~
			"('copilot', '/profiles/one', 'same-id', 2, '/workspace', 'Stale Copilot title', 0), " ~
			"('other', '/profiles/one', 'same-id', 3, '/workspace', 'Other session', 1);"
		);
		legacy.db.db.exec("ALTER TABLE tasks DROP COLUMN creator_tid;");
		legacy.db.db.exec("DROP TABLE auth_sessions;");
		legacy.db.db.exec("ALTER TABLE task_deps DROP COLUMN result;");
		legacy.db.db.exec("ALTER TABLE tasks DROP COLUMN yielded;");
		legacy.db.db.exec("ALTER TABLE questions DROP COLUMN reminded;");
		legacy.db.db.exec("ALTER TABLE tasks DROP COLUMN overrides;");
		legacy.db.db.exec("ALTER TABLE tasks DROP COLUMN first_submission_accepted;");
		dropImportableIdentitySchema(legacy);
		legacy.db.db.exec("PRAGMA user_version = 25;");
	}

	auto persistence = Persistence(dbPath, Durability.fast);
	int userVersion;
	foreach (int value; persistence.db.stmt!"PRAGMA user_version".iterate())
		userVersion = value;
	assert(userVersion == 53);
	assert(persistence.loadSessionMetaCache() ==
		[Persistence.CacheRow("other", "/profiles/one", "same-id", 3, "/workspace", "Other session", true)]);
}

@("Upgrading from schema 37 invalidates Claude, Copilot, and Codex metadata")
unittest
{
	import std.path : buildPath;

	auto scratch = TestDir("db");
	auto dbPath = buildPath(scratch.path, "cydo-native-title-migration.sqlite");
	{
		auto legacy = Persistence(dbPath, Durability.fast);
		legacy.upsertSessionMetaCache("claude", "/profiles/one", "same-id", 1,
			"/workspace", "Stale Claude title", true);
		legacy.upsertSessionMetaCache("copilot", "/profiles/one", "same-id", 2,
			"/workspace", "Copilot title", true);
		legacy.upsertSessionMetaCache("codex", "/profiles/one", "same-id", 3,
			"/workspace", "Codex title", true);
		legacy.upsertSessionMetaCache("other", "/profiles/one", "same-id", 4,
			"/workspace", "Other title", true);
		dropDraftImageSchema(legacy);
		removeVirtualTaskSchema(legacy);
		legacy.db.db.exec("PRAGMA user_version = 37;");
	}

	auto persistence = Persistence(dbPath, Durability.fast);
	int userVersion;
	foreach (int value; persistence.db.stmt!"PRAGMA user_version".iterate())
		userVersion = value;
	assert(userVersion == 53);
	assert(persistence.loadSessionMetaCache() ==
		[Persistence.CacheRow("other", "/profiles/one", "same-id", 4, "/workspace", "Other title", true)]);
}

@("Upgrading from schema 38 invalidates Copilot and Codex metadata")
unittest
{
	import std.algorithm : sort;
	import std.path : buildPath;

	auto scratch = TestDir("db");
	auto dbPath = buildPath(scratch.path, "cydo-copilot-title-migration.sqlite");
	{
		auto legacy = Persistence(dbPath, Durability.fast);
		legacy.upsertSessionMetaCache("claude", "/profiles/one", "same-id", 1,
			"/workspace", "Claude title", true);
		legacy.upsertSessionMetaCache("copilot", "/profiles/one", "same-id", 2,
			"/workspace", "Stale Copilot title", true);
		legacy.upsertSessionMetaCache("codex", "/profiles/one", "same-id", 3,
			"/workspace", "Codex title", true);
		legacy.upsertSessionMetaCache("other", "/profiles/one", "same-id", 4,
			"/workspace", "Other title", true);
		dropDraftImageSchema(legacy);
		removeVirtualTaskSchema(legacy);
		legacy.db.db.exec("PRAGMA user_version = 38;");
	}

	auto persistence = Persistence(dbPath, Durability.fast);
	int userVersion;
	foreach (int value; persistence.db.stmt!"PRAGMA user_version".iterate())
		userVersion = value;
	assert(userVersion == 53);
	auto rows = persistence.loadSessionMetaCache();
	rows.sort!((a, b) => a.driverName < b.driverName);
	assert(rows == [
		Persistence.CacheRow("claude", "/profiles/one", "same-id", 1, "/workspace", "Claude title", true),
		Persistence.CacheRow("other", "/profiles/one", "same-id", 4, "/workspace", "Other title", true),
	]);
}


unittest
{
	import std.file : exists, rmdirRecurse;
	import std.path : buildPath;

	auto scratch = TestDir("db");
	auto root = buildPath(scratch.path, "cydo-yield-gate-migration-unittest");
	scope (exit)
		if (exists(root))
			rmdirRecurse(root);
	auto path = buildPath(root, "cydo.db");
	{
		auto old = Persistence(path, Durability.fast);
		old.createTask("workspace", "project");
		removeVirtualTaskSchema(old);
		old.db.db.exec("ALTER TABLE tasks DROP COLUMN yield_gates_nagged;");
		old.db.db.exec("ALTER TABLE tasks DROP COLUMN creator_tid;");
		old.db.db.exec("ALTER TABLE tasks DROP COLUMN overrides;");
		old.db.db.exec("ALTER TABLE tasks DROP COLUMN first_submission_accepted;");
		old.db.db.exec("DROP TABLE questions;");
		old.db.db.exec("ALTER TABLE task_deps DROP COLUMN batch_id;");
		old.db.db.exec("ALTER TABLE task_deps DROP COLUMN ordinal;");
		old.db.db.exec("DROP TABLE auth_sessions;");
		old.db.db.exec("ALTER TABLE task_deps DROP COLUMN result;");
		old.db.db.exec("ALTER TABLE tasks DROP COLUMN yielded;");
		dropImportableIdentitySchema(old);
		old.db.db.exec("PRAGMA user_version = 23;");
	}
	auto upgraded = Persistence(path, Durability.fast);
	auto rows = upgraded.loadTasks();
	assert(rows.length == 1);
	assert(rows[0].workspace == "workspace");
	assert(rows[0].projectPath == "project");
	assert(rows[0].naggedYieldGates.ids.length == 0);
}

unittest
{
	import std.file : exists, remove, tempDir;
	import std.path : buildPath;

	auto scratch = TestDir("db");
	auto dbPath = buildPath(scratch.path, "cydo-task-batch-migration.sqlite");
	scope(exit) if (exists(dbPath)) remove(dbPath);

	{
		auto legacy = Database(dbPath);
		legacy.db.exec("CREATE TABLE tasks (" ~
			"tid INTEGER PRIMARY KEY, status TEXT NOT NULL, task_type TEXT NOT NULL DEFAULT 'blank', parent_tid INTEGER, " ~
			"description TEXT NOT NULL DEFAULT '', agent_session_id TEXT, relation_type TEXT NOT NULL DEFAULT '', " ~
			"created_at INTEGER, last_active INTEGER, yield_gates_nagged INTEGER NOT NULL DEFAULT 0);");
		legacy.db.exec("INSERT INTO tasks (tid, status) VALUES " ~
			"(1, 'completed'), (2, 'completed'), (3, 'completed'), (4, 'completed'), " ~
			"(5, 'failed'), (6, 'pending'), " ~
			"(7, 'waiting'), (8, 'active'), (9, 'completed');");
		legacy.db.exec("CREATE TABLE task_deps (" ~
			"parent_tid INTEGER NOT NULL, child_tid INTEGER NOT NULL, " ~
			"PRIMARY KEY (parent_tid, child_tid));");
		legacy.db.exec("INSERT INTO task_deps VALUES " ~
			"(1, 2), (1, 3), (1, 4), (5, 6), (7, 9), (7, 8), (7, 10), (11, 6);");
		legacy.db.exec(sessionMetaCacheSchema);
		legacy.db.exec("PRAGMA user_version = 24;");
	}

	auto persistence = Persistence(dbPath, Durability.fast);
	assert(persistence.loadTaskDeps() == [PersistedBatch(7, 8, [8, 9], ["", ""])]);
	int[] ordinals;
	foreach (int ordinal; persistence.db.stmt!"SELECT ordinal FROM task_deps ORDER BY child_tid".iterate())
		ordinals ~= ordinal;
	assert(ordinals == [0, 1]);
}

unittest
{
	import std.file : exists, remove, tempDir;
	import std.path : buildPath;
	import std.uuid : randomUUID;

	auto scratch = TestDir("db");
	auto dbPath = buildPath(scratch.path, "cydo-task-creator.sqlite");
	scope (exit)
		if (exists(dbPath))
			remove(dbPath);

	int tid;
	{
		auto legacy = Persistence(dbPath, Durability.fast);
		tid = legacy.createTask("workspace", "project");
		removeVirtualTaskSchema(legacy);
		legacy.db.db.exec("ALTER TABLE tasks DROP COLUMN creator_tid;");
		legacy.db.db.exec("DROP TABLE auth_sessions;");
		legacy.db.db.exec("ALTER TABLE task_deps DROP COLUMN result;");
		legacy.db.db.exec("ALTER TABLE tasks DROP COLUMN yielded;");
		legacy.db.db.exec("ALTER TABLE questions DROP COLUMN reminded;");
		legacy.db.db.exec("ALTER TABLE tasks DROP COLUMN overrides;");
		legacy.db.db.exec("ALTER TABLE tasks DROP COLUMN first_submission_accepted;");
		dropImportableIdentitySchema(legacy);
		legacy.db.db.exec("PRAGMA user_version = 26;");
	}

	auto persistence = Persistence(dbPath, Durability.fast);
	int userVersion;
	foreach (int value; persistence.db.stmt!"PRAGMA user_version".iterate())
		userVersion = value;
	assert(userVersion == 53);

	auto rows = persistence.loadTasks();
	assert(rows.length == 1 && rows[0].tid == tid && rows[0].creatorTid == 0);
	persistence.setCreatorTid(tid, 7);
	auto reopenedRows = Persistence(dbPath, Durability.fast).loadTasks();
	assert(reopenedRows.length == 1 && reopenedRows[0].tid == tid
		&& reopenedRows[0].creatorTid == 7);
}

unittest
{
	import std.file : exists, remove, tempDir;
	import std.path : buildPath;

	auto scratch = TestDir("db");
	auto dbPath = buildPath(scratch.path, "cydo-question-id-reopen.sqlite");
	scope(exit) if (exists(dbPath)) remove(dbPath);

	int first, deleted;
	{
		auto persistence = Persistence(dbPath, Durability.fast);
		first = persistence.insertQuestion(1, 2, "keep");
		deleted = persistence.insertQuestion(2, 1, "delete");
		assert(deleted > first);
		persistence.deleteQuestion(deleted);
	}

	auto persistence = Persistence(dbPath, Durability.fast);
	auto next = persistence.insertQuestion(1, 2, "after reopen");
	assert(next > deleted);
	assert(persistence.loadQuestions() == [
		QuestionRecord(first, 1, 2, "keep"),
		QuestionRecord(next, 1, 2, "after reopen"),
	]);
}

@("Deleting a question preserves an open reader's snapshot")
unittest
{
	import std.file : mkdir, rmdirRecurse, tempDir;
	import std.path : buildPath;
	import std.uuid : randomUUID;

	auto scratch = TestDir("db");
	auto dir = scratch.path;

	auto dbPath = buildPath(dir, "cydo.sqlite");
	auto persistence = Persistence(dbPath, Durability.durable);
	auto qid = persistence.insertQuestion(1, 2, "delete while reading");

	auto reader = Database(dbPath);
	reader.db.exec("PRAGMA query_only = ON;");
	reader.db.exec("BEGIN;");
	scope (exit) reader.db.exec("ROLLBACK;");

	int[] readQuestionIds()
	{
		int[] ids;
		foreach (int id; reader.stmt!"SELECT qid FROM questions".iterate())
			ids ~= id;
		return ids;
	}

	assert(readQuestionIds() == [qid]);
	persistence.deleteQuestion(qid);
	assert(readQuestionIds() == [qid]);
	assert(persistence.loadQuestions().length == 0);
}

@("A locked WAL upgrade reports the database path")
unittest
{
	import std.exception : collectException;
	import std.file : mkdir, rmdirRecurse, tempDir;
	import std.path : buildPath;
	import std.string : startsWith;
	import std.uuid : randomUUID;

	import ae.sys.database : selectValue;
	import ae.sys.sqlite3 : SQLiteException;

	auto scratch = TestDir("db");
	auto dir = scratch.path;
	auto dbPath = buildPath(dir, "cydo.sqlite");
	{
		auto legacy = Persistence(dbPath, Durability.fast);
	}

	auto reader = Database(dbPath);
	reader.db.exec("BEGIN;");
	scope (exit) reader.db.exec("ROLLBACK;");
	assert(reader.stmt!"SELECT COUNT(*) FROM questions".iterate().selectValue!int == 0);

	auto failure = collectException(Persistence(dbPath, Durability.durable));
	assert(failure !is null);
	assert(failure.msg.startsWith("Could not enable SQLite WAL for " ~ dbPath ~ ": "));
	assert(cast(SQLiteException) failure.next);
}

@("A newer database schema is reported as a schema error")
unittest
{
	import std.exception : collectException;
	import std.file : remove, tempDir;
	import std.path : buildPath;
	import std.uuid : randomUUID;

	auto scratch = TestDir("db");
	auto dbPath = buildPath(scratch.path, "fixture.sqlite");
	scope (exit) remove(dbPath);
	{
		auto future = Database(dbPath);
		future.db.exec("PRAGMA user_version = 1000000;");
	}

	auto failure = collectException(Persistence(dbPath, Durability.fast));
	assert(failure !is null);
	assert(failure.msg == "Database schema version newer than latest supported by this program!");
}

@("migration 30 leaves legacy batch results null")
unittest
{
	import std.file : remove, tempDir;
	import std.path : buildPath;
	import std.uuid : randomUUID;

	auto scratch = TestDir("db");
	auto path = buildPath(scratch.path, "fixture.sqlite");
	scope(exit) remove(path);
	{
		auto legacy = Database(path);
		legacy.db.exec("CREATE TABLE task_deps (parent_tid INTEGER, child_tid INTEGER, batch_id INTEGER, ordinal INTEGER);");
		legacy.db.exec("INSERT INTO task_deps VALUES (1, 2, 2, 0);");
		legacy.db.exec("CREATE TABLE tasks (tid INTEGER PRIMARY KEY, status TEXT NOT NULL, task_type TEXT NOT NULL DEFAULT 'blank', " ~
			"description TEXT NOT NULL DEFAULT '', agent_session_id TEXT, relation_type TEXT NOT NULL DEFAULT '', parent_tid INTEGER, " ~
			"created_at INTEGER, last_active INTEGER, yield_gates_nagged INTEGER NOT NULL DEFAULT 0);");
		legacy.db.exec(questionsSchema);
		legacy.db.exec(sessionMetaCacheSchema);
		legacy.db.exec("PRAGMA user_version = 30;");
	}
	auto persistence = Persistence(path, Durability.fast);
	assert(persistence.loadTaskDeps() == [PersistedBatch(1, 2, [2], [""])]);
	int[] nullResults;
	foreach (int isNull; persistence.db.stmt!"SELECT result IS NULL FROM task_deps".iterate())
		nullResults ~= isNull;
	assert(nullResults == [1]);
}

unittest
{
	auto persistence = Persistence(":memory:", Durability.fast);
	persistence.addTaskDep(1, 4, 3, 1);
	persistence.addTaskDep(1, 8, 8, 0);
	persistence.addTaskDep(1, 3, 3, 0);
	assert(persistence.loadTaskDeps() == [
		PersistedBatch(1, 3, [3, 4], ["", ""]), PersistedBatch(1, 8, [8], [""]),
	]);

	enum result = `{"summary":"work completed","status":"success"}`;
	persistence.setTaskDepResult(3, 4, result);
	assert(persistence.loadTaskDeps() == [
		PersistedBatch(1, 3, [3, 4], ["", result]), PersistedBatch(1, 8, [8], [""]),
	]);

	// Handoff replaces the first child without changing the batch ID or slot.
	persistence.replaceTaskDepChild(3, 3, 9);
	assert(persistence.loadTaskDeps() == [
		PersistedBatch(1, 3, [9, 4], ["", result]), PersistedBatch(1, 8, [8], [""]),
	]);
	int[] nullResults;
	foreach (int isNull; persistence.db.stmt!"SELECT result IS NULL FROM task_deps WHERE child_tid = 9".iterate())
		nullResults ~= isNull;
	assert(nullResults == [1]);
}

unittest
{
	auto persistence = Persistence(":memory:", Durability.fast);
	auto tid = persistence.createTask();
	auto other = persistence.createTask();
	auto third = persistence.createTask();
	persistence.insertQuestion(tid, other, "outgoing");
	persistence.insertQuestion(other, tid, "incoming");
	auto unrelated = persistence.insertQuestion(other, third, "unrelated");

	persistence.deleteTask(tid);
	assert(persistence.loadQuestions() == [
		QuestionRecord(unrelated, other, third, "unrelated"),
	]);
}

unittest
{
	auto persistence = Persistence(":memory:", Durability.fast);
	auto tid = persistence.createTask();
	auto row = persistence.loadTasks()[0];
	assert(row.tid == tid);
	assert(row.taskType == "blank");
	assert(row.createdAt != 0 && row.lastActive == row.createdAt);
}

version (unittest)
private void assertEmptyTaskText(string column)(ref Persistence persistence, int tid)
{
	string[] values;
	foreach (string value;
		persistence.db.stmt!("SELECT quote(" ~ column ~ ") FROM tasks WHERE tid = ?").iterate(tid))
		values ~= value;
	assert(values == ["''"], column ~ " must contain empty TEXT");
}

@("Creating a task stores null optional strings as empty text")
unittest
{
	auto persistence = Persistence(":memory:", Durability.fast);
	auto tid = persistence.createTask(null, null, "claude", null);
	assertEmptyTaskText!"workspace"(persistence, tid);
	assertEmptyTaskText!"project_path"(persistence, tid);
	assertEmptyTaskText!"entry_point"(persistence, tid);
}

@("Creating a fork stores null optional strings as empty text")
unittest
{
	auto persistence = Persistence(":memory:", Durability.fast);
	auto parentTid = persistence.createTask();
	auto tid = createForkTask(persistence, parentTid, "fork-session", null, null, "Parent", null);
	assertEmptyTaskText!"workspace"(persistence, tid);
	assertEmptyTaskText!"project_path"(persistence, tid);
	assertEmptyTaskText!"description"(persistence, tid);
}

@("Task setters clear populated text fields when passed null")
unittest
{
	auto persistence = Persistence(":memory:", Durability.fast);
	auto tid = persistence.createTask("local", "/project", "claude", "initial entry point");
	persistence.setTitle(tid, "Initial title");
	persistence.setDescription(tid, "Initial description");
	persistence.setRelationType(tid, "fork");
	persistence.setTaskStartHead(tid, "7f3a9c2");
	persistence.writeDraft(tid, "Initial draft");

	persistence.setTitle(tid, null);
	assertEmptyTaskText!"title"(persistence, tid);
	persistence.setDescription(tid, null);
	assertEmptyTaskText!"description"(persistence, tid);
	persistence.setEntryPoint(tid, null);
	assertEmptyTaskText!"entry_point"(persistence, tid);
	persistence.setRelationType(tid, null);
	assertEmptyTaskText!"relation_type"(persistence, tid);
	persistence.setTaskStartHead(tid, null);
	assertEmptyTaskText!"task_start_head"(persistence, tid);
	persistence.writeDraft(tid, null);
	assertEmptyTaskText!"draft"(persistence, tid);
}

@("Promoting an importable task clears its workspace when passed null")
unittest
{
	auto persistence = Persistence(":memory:", Durability.fast);
	auto tid = persistence.createTask("old-workspace", "/project");
	persistence.setStatus(tid, "importable");

	persistence.promoteImportableTask(tid, null);

	assertEmptyTaskText!"workspace"(persistence, tid);
	assert(persistence.loadTasks()[0].status == "completed");
}

@("Normalizing a populated task project path to null stores empty text")
unittest
{
	auto persistence = Persistence(":memory:", Durability.fast);
	auto tid = persistence.createTask("local", "/project");
	persistence.normalizeProjectPaths((string path) {
		assert(path == "/project");
		return cast(string) null;
	});
	assertEmptyTaskText!"project_path"(persistence, tid);
}

unittest // Legacy auth sessions keep their cookies and receive distinct public IDs.
{
	import std.file : remove, tempDir;
	import std.path : buildPath;
	import std.uuid : randomUUID;

	// Migration indices start at zero, so version 28 has already applied migration 27.
	foreach (versionNumber; [28, 29])
	{
		auto scratch = TestDir("db");
		auto path = buildPath(scratch.path, "cydo-auth-migration.sqlite");
		scope (exit) remove(path);
		{
			auto legacy = Database(path);
			legacy.db.exec("CREATE TABLE task_deps (parent_tid INTEGER, child_tid INTEGER);");
			legacy.db.exec("CREATE TABLE tasks (tid INTEGER PRIMARY KEY, status TEXT NOT NULL, task_type TEXT NOT NULL DEFAULT 'blank', " ~
				"description TEXT NOT NULL DEFAULT '', agent_session_id TEXT, relation_type TEXT NOT NULL DEFAULT '', parent_tid INTEGER, " ~
				"created_at INTEGER, last_active INTEGER, yield_gates_nagged INTEGER NOT NULL DEFAULT 0);");
			legacy.db.exec("CREATE TABLE auth_sessions ("
				~ "token_hash TEXT PRIMARY KEY NOT NULL, credential_epoch TEXT NOT NULL, "
				~ "auth_method TEXT NOT NULL CHECK (auth_method IN ('password', 'login_link')), "
				~ "created_at INTEGER NOT NULL, last_seen_at INTEGER NOT NULL);");
			legacy.db.exec("INSERT INTO auth_sessions VALUES "
				~ "('legacy-a', 'epoch', 'password', 100, 200), ('legacy-b', 'epoch', 'login_link', 300, 400);");
			if (versionNumber == 29)
			{
				legacy.db.exec("ALTER TABLE auth_sessions ADD COLUMN persistent INTEGER NOT NULL DEFAULT 1;");
				legacy.db.exec("UPDATE auth_sessions SET persistent = 0 WHERE token_hash = 'legacy-a';");
			}
			legacy.db.exec(questionsSchema);
			legacy.db.exec(sessionMetaCacheSchema);
			legacy.db.exec(versionNumber == 28 ? "PRAGMA user_version = 28;" : "PRAGMA user_version = 29;");
		}

		auto migrated = Persistence(path, Durability.fast);
		struct Row
		{
			string hash, epoch, method;
			long created, seen;
			int persistent;
			string id, agent, peer;
		}
		Row[] rows;
		foreach (string hash, string epoch, string method, long created, long seen, int persistent,
			string id, string agent, string peer; migrated.db.stmt!("SELECT token_hash, credential_epoch, auth_method, "
			~ "created_at, last_seen_at, persistent, id, user_agent, peer_address "
			~ "FROM auth_sessions ORDER BY token_hash").iterate())
			rows ~= Row(hash, epoch, method, created, seen, persistent, id, agent, peer);
		assert(rows.length == 2);
		auto firstId = rows[0].id;
		auto secondId = rows[1].id;
		assert(firstId.length && secondId.length && firstId != secondId);
		assert(rows[0] == Row("legacy-a", "epoch", "password", 100, 200, versionNumber == 28 ? 1 : 0, firstId, "", ""));
		assert(rows[1] == Row("legacy-b", "epoch", "login_link", 300, 400, 1, secondId, "", ""));
	}
}

@("migration 31 preserves legacy report and nag bits without opening a yield")
unittest
{
	import std.file : remove, tempDir;
	import std.path : buildPath;
	import std.uuid : randomUUID;

	auto scratch = TestDir("db");
	auto path = buildPath(scratch.path, "fixture.sqlite");
	scope (exit) remove(path);
	{
		auto legacy = Persistence(path, Durability.fast);
		auto tid = legacy.createTask();
		legacy.setResultText(tid, "legacy report");
		legacy.db.db.exec("ALTER TABLE tasks DROP COLUMN yielded;");
		legacy.db.db.exec("ALTER TABLE questions DROP COLUMN reminded;");
		legacy.db.db.exec("ALTER TABLE tasks DROP COLUMN overrides;");
		legacy.db.db.exec("ALTER TABLE tasks DROP COLUMN first_submission_accepted;");
		dropImportableIdentitySchema(legacy);
		removeVirtualTaskSchema(legacy);
		legacy.db.db.exec("UPDATE tasks SET yield_gates_nagged = 1;");
		legacy.db.db.exec("PRAGMA user_version = 31;");
	}
	auto row = Persistence(path, Durability.fast).loadTasks()[0];
	assert(!row.yielded && row.resultText == "legacy report" && row.naggedYieldGates.ids == ["outputs"]);
}

@("Migrating the previous schema converts each nagged gate mask to its gate IDs")
unittest
{
	import ae.sys.database : selectValue;
	import std.algorithm : sort;

	auto fixture = TestDir("gm");
	auto path = fixture.path ~ "/gates.db";
	const long[] masks = [0, 1, 2, 4, 7];
	int[] tids;
	{
		auto previous = Persistence(path, Durability.fast);
		foreach (mask; masks)
			tids ~= previous.createTask("local");
		restoreYieldGateMask(previous);
		foreach (i, mask; masks)
			previous.db.stmt!"UPDATE tasks SET yield_gates_nagged = ? WHERE tid = ?".exec(mask, tids[i]);
		previous.db.db.exec("PRAGMA user_version = 52;");
	}

	auto migrated = Persistence(path, Durability.fast);
	assert(migrated.db.stmt!"PRAGMA user_version".iterate().selectValue!int == 53);
	string[][int] loaded;
	foreach (row; migrated.loadTasks())
		loaded[row.tid] = row.naggedYieldGates.ids.dup.sort.release;
	assert(loaded[tids[0]].length == 0);
	assert(loaded[tids[1]] == ["outputs"]);
	assert(loaded[tids[2]] == ["disk-cleanup"]);
	assert(loaded[tids[3]] == ["worktree-branch"]);
	assert(loaded[tids[4]] == ["disk-cleanup", "outputs", "worktree-branch"]);
}

@("An unknown nagged gate ID survives a load and save")
unittest
{
	auto fixture = TestDir("gu");
	auto path = fixture.path ~ "/gates.db";
	int tid;
	{
		auto persistence = Persistence(path, Durability.fast);
		tid = persistence.createTask("local");
		persistence.setYieldGatesNagged(tid, NaggedGates(["plugin.future-gate", "outputs"]));
	}
	{
		auto persistence = Persistence(path, Durability.fast);
		auto loaded = persistence.loadTasks()[0].naggedYieldGates;
		loaded.mark("disk-cleanup");
		persistence.setYieldGatesNagged(tid, loaded);
	}
	assert(Persistence(path, Durability.fast).loadTasks()[0].naggedYieldGates.ids
		== ["plugin.future-gate", "outputs", "disk-cleanup"]);
}

@("persisting a yielded outcome stores the report and marker on its task")
unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;

	auto persistence = Persistence(":memory:", Durability.fast);
	auto tid = persistence.createTask();
	auto otherTid = persistence.createTask();
	// Reject an intermediate row in which only one column has changed.
	persistence.db.db.exec("CREATE TRIGGER require_atomic_yield AFTER UPDATE ON tasks "
		~ "WHEN (NEW.result_text IS 'yielded report') IS NOT (NEW.yielded = 1) "
		~ "BEGIN SELECT RAISE(ABORT, 'partial yielded outcome'); END;");
	persistence.setYieldedOutcome(tid, "yielded report");
	auto rows = persistence.loadTasks();
	assert(rows[0].tid == tid && rows[0].yielded && rows[0].resultText == "yielded report");
	assert(rows[1].tid == otherTid && !rows[1].yielded && rows[1].resultText.length == 0);
	assertThrown!AssertError(persistence.setYieldedOutcome(otherTid + 1, "missing task"));
}

unittest
{
	import std.file : mkdirRecurse, rmdirRecurse, tempDir;
	import std.path : buildPath;
	import std.process : thisProcessID;
	import std.conv : to;

	auto scratch = TestDir("db");
	auto root = scratch.path;
	auto dbPath = buildPath(root, "cydo.db");
	int tid;
	{
		auto legacy = Persistence(dbPath, Durability.fast);
		tid = legacy.createTask("workspace", "project");
		legacy.setTitle(tid, "legacy task");
		legacy.db.db.exec("ALTER TABLE tasks DROP COLUMN overrides;");
		legacy.db.db.exec("ALTER TABLE tasks DROP COLUMN first_submission_accepted;");
		dropImportableIdentitySchema(legacy);
		removeVirtualTaskSchema(legacy);
		legacy.db.db.exec("PRAGMA user_version = 33;");
	}

	enum overrides = `{"effort":"high","read_only":false}`;
	{
		auto upgraded = Persistence(dbPath, Durability.fast);
		int userVersion;
		foreach (int value; upgraded.db.stmt!"PRAGMA user_version".iterate())
			userVersion = value;
		assert(userVersion == 53);

		auto rows = upgraded.loadTasks();
		assert(rows.length == 1);
		assert(rows[0].tid == tid && rows[0].title == "legacy task");
		assert(rows[0].overrides == "{}");
		upgraded.setOverrides(tid, overrides);
	}
	auto reopened = Persistence(dbPath, Durability.fast);
	assert(reopened.loadTasks()[0].overrides == overrides);
}

unittest // Accepted empty submissions survive a restart and legacy history marks the boundary.
{
	import std.file : remove, tempDir;
	import std.path : buildPath;
	import std.uuid : randomUUID;

	auto scratch = TestDir("db");
	auto path = buildPath(scratch.path, "fixture.sqlite");
	scope (exit) remove(path);
	int draft;
	int legacyText;
	int legacyImage;
	int workflowChild;
	{
		auto legacy = Persistence(path, Durability.fast);
		draft = legacy.createTask();
		legacyText = legacy.createTask();
		legacyImage = legacy.createTask();
		workflowChild = legacy.createTask();
		legacy.setRelationType(workflowChild, "continuation");
		legacy.setDescription(legacyText, "first message");
		legacy.setAgentSessionId(legacyImage, "native-session");
		legacy.setStatus(legacyImage, "completed");
		legacy.setAgentSessionId(draft, "opened-before-acceptance");
		legacy.db.db.exec("ALTER TABLE tasks DROP COLUMN first_submission_accepted;");
		dropImportableIdentitySchema(legacy);
		removeVirtualTaskSchema(legacy);
		legacy.db.db.exec("PRAGMA user_version = 34;");
	}
	{
		auto migrated = Persistence(path, Durability.fast);
		auto rows = migrated.loadTasks();
		assert(rows.length == 4);
		bool[int] acceptedByTid;
		foreach (row; rows)
			acceptedByTid[row.tid] = row.firstSubmissionAccepted;
		assert((draft in acceptedByTid) && (legacyText in acceptedByTid) && (legacyImage in acceptedByTid));
		assert(workflowChild in acceptedByTid);
		assert(!acceptedByTid[draft] && acceptedByTid[legacyText] && acceptedByTid[legacyImage]
			&& acceptedByTid[workflowChild]);
		migrated.recordFirstSubmission(draft, null);
	}
	auto reopened = Persistence(path, Durability.fast);
	import std.algorithm : find;
	import std.range : empty, front;
	auto rows = reopened.loadTasks().find!(row => row.tid == draft);
	assert(!rows.empty);
	assert(rows.front.firstSubmissionAccepted && rows.front.description.length == 0);
}

version (unittest)
private void dropDraftImageSchema(ref Persistence persistence)
{
	persistence.db.db.exec("DROP TRIGGER draft_images_task_delete;");
	persistence.db.db.exec("DROP TABLE draft_images;");
}

version (unittest)
private void dropImportableIdentitySchema(ref Persistence persistence)
{
	dropDraftImageSchema(persistence);
	persistence.db.db.exec("DROP INDEX tasks_importable_session;");
	persistence.db.db.exec("ALTER TABLE tasks DROP COLUMN native_driver;");
	persistence.db.db.exec("ALTER TABLE tasks DROP COLUMN native_profile_root;");
}

@("Migration 36 discards legacy offers and preserves completed tasks")
unittest
{
	import std.file : remove, tempDir;
	import std.path : buildPath;
	import std.uuid : randomUUID;

	auto scratch = TestDir("db");
	auto path = buildPath(scratch.path, "fixture.sqlite");
	scope(exit) remove(path);
	Persistence.TaskRow completed;
	{
		auto legacy = Persistence(path, Durability.fast);
		auto importableTid = legacy.createTask("", "/project");
		legacy.setStatus(importableTid, "importable");
		legacy.setAgentSessionId(importableTid, "offered-session");
		auto completedTid = legacy.createTask("local", "/project");
		legacy.setStatus(completedTid, "completed");
		legacy.setAgentSessionId(completedTid, "completed-session");
		legacy.setTitle(completedTid, "Completed task");
		foreach (row; legacy.loadTasks())
			if (row.tid == completedTid)
				completed = row;
		dropImportableIdentitySchema(legacy);
		removeVirtualTaskSchema(legacy);
		legacy.db.db.exec("PRAGMA user_version = 36;");
	}

	auto migrated = Persistence(path, Durability.fast);
	assert(migrated.loadTasks() == [completed]);
	auto newTid = migrated.createTask("local", "/project");
	assertEmptyTaskText!"native_driver"(migrated, newTid);
	assertEmptyTaskText!"native_profile_root"(migrated, newTid);
	int[] versions;
	foreach (int value; migrated.db.stmt!"PRAGMA user_version".iterate())
		versions ~= value;
	assert(versions == [53]);
}

@("Importable tasks round-trip their identity and metadata")
unittest
{
	auto persistence = Persistence(":memory:", Durability.fast);
	auto tid = persistence.createImportableTask("/project", "test", "codex",
		"/profile", "session", "Offer", 12, 34);
	assert(persistence.loadImportableIdentities() ==
		[Persistence.ImportableIdentity(tid, "codex", "/profile", "session")]);

	auto rows = persistence.loadTasks();
	assert(rows.length == 1);
	auto row = rows[0];
	assert(row.tid == tid && row.status == "importable" && row.title == "Offer"
		&& row.lastActive == 34 && row.createdAt == 12 && row.projectPath == "/project"
		&& row.agentName == "test");
	assert(row.taskType == "blank");
}

@("Importable session uniqueness includes the profile root")
unittest
{
	import std.exception : assertThrown;

	auto persistence = Persistence(":memory:", Durability.fast);
	auto first = persistence.createImportableTask("/project", "test", "codex",
		"/first", "session", "First offer", 12, 34);
	assertThrown(persistence.createImportableTask("/other-project", "other-agent", "codex",
		"/first", "session", "Duplicate identity", 56, 78));
	auto second = persistence.createImportableTask("/project", "test", "codex",
		"/second", "session", "Second offer", 12, 34);
	assert(first != second && persistence.loadImportableIdentities().length == 2);
}

@("Importable metadata updates preserve identity and require importable status")
unittest
{
	import std.exception : assertThrown;

	auto persistence = Persistence(":memory:", Durability.fast);
	auto tid = persistence.createImportableTask("/project", "test", "codex",
		"/profile", "session", "Offer", 12, 34);
	auto identities = persistence.loadImportableIdentities();
	auto expected = persistence.loadTasks()[0];
	expected.projectPath = "/other-project";
	expected.agentName = "other-agent";
	expected.title = "Updated offer";
	expected.lastActive = 56;
	persistence.updateImportableTask(tid, expected.projectPath, expected.agentName,
		expected.title, expected.lastActive);
	assert(persistence.loadTasks() == [expected]);
	assert(persistence.loadImportableIdentities() == identities);

	persistence.promoteImportableTask(tid, "local");
	auto promoted = persistence.loadTasks();
	assertThrown(persistence.updateImportableTask(tid, "/unexpected", "test", "Unexpected", 78));
	assert(persistence.loadTasks() == promoted);
}

@("Draft images round-trip bytes and list metadata in append order")
unittest
{
	auto persistence = Persistence(":memory:", Durability.fast);
	auto tid = persistence.createTask();
	auto first = DraftImage("z", "first.png", "image/png");
	auto second = DraftImage("a", "second.webp", "image/webp");
	ubyte[] firstBytes = [0x89, 0x00, 0xff];
	ubyte[] secondBytes = [0xff, 0x00, 0x80];
	assert(persistence.draftImageSequence() == 0);
	auto firstSeq = persistence.addDraftImage(tid, first.id, first.name, first.media_type, firstBytes);
	auto secondSeq = persistence.addDraftImage(tid, second.id, second.name, second.media_type, secondBytes);
	assert(firstSeq > 0 && secondSeq > firstSeq);
	assert(persistence.draftImageSequence() == secondSeq);

	assert(persistence.loadDraftImageMetadata()[tid] == [first, second]);
	auto loadedFirst = persistence.loadDraftImage(tid, first.id);
	assert(!loadedFirst.isNull && loadedFirst.get.meta == first && loadedFirst.get.data == firstBytes);
	auto loadedSecond = persistence.loadDraftImage(tid, second.id);
	assert(!loadedSecond.isNull && loadedSecond.get.meta == second && loadedSecond.get.data == secondBytes);
}

@("Removing draft images is scoped to the task and ignores missing ids")
unittest
{
	auto persistence = Persistence(":memory:", Durability.fast);
	auto tid = persistence.createTask();
	auto otherTid = persistence.createTask();
	persistence.addDraftImage(tid, "first", "first.png", "image/png", [1]);
	persistence.addDraftImage(tid, "second", "second.png", "image/png", [2]);
	persistence.addDraftImage(tid, "remaining", "remaining.png", "image/png", [3]);
	persistence.addDraftImage(otherTid, "first", "other.png", "image/png", [4]);

	persistence.removeDraftImages(tid, ["first", "missing", "second"]);

	assert(persistence.loadDraftImage(tid, "first").isNull);
	assert(persistence.loadDraftImage(tid, "second").isNull);
	assert(persistence.loadDraftImageMetadata() == [
		tid: [DraftImage("remaining", "remaining.png", "image/png")],
		otherTid: [DraftImage("first", "other.png", "image/png")],
	]);
}

@("Adding a duplicate draft image id throws and preserves the original")
unittest
{
	import ae.sys.sqlite3 : SQLiteException;
	import std.exception : assertThrown;

	auto persistence = Persistence(":memory:", Durability.fast);
	auto tid = persistence.createTask();
	auto original = DraftImage("same", "original.png", "image/png");
	persistence.addDraftImage(tid, original.id, original.name, original.media_type, [1]);
	assertThrown!SQLiteException(
		persistence.addDraftImage(tid, original.id, "replacement.webp", "image/webp", [2]));

	auto loaded = persistence.loadDraftImage(tid, original.id);
	assert(!loaded.isNull && loaded.get.meta == original && loaded.get.data == [1]);
	assert(persistence.loadDraftImageMetadata()[tid] == [original]);
}

@("Deleting tasks through either path removes only their draft images")
unittest
{
	auto persistence = Persistence(":memory:", Durability.fast);
	auto apiTid = persistence.createTask();
	auto rawTid = persistence.createTask();
	auto remainingTid = persistence.createTask();
	auto image = DraftImage("shared", "draft.png", "image/png");
	foreach (tid; [apiTid, rawTid, remainingTid])
		persistence.addDraftImage(tid, image.id, image.name, image.media_type, [1]);

	persistence.deleteTask(apiTid);
	assert(persistence.loadDraftImageMetadata() == [rawTid: [image], remainingTid: [image]]);

	persistence.db.stmt!"DELETE FROM tasks WHERE tid = ?".exec(rawTid);
	assert(persistence.loadDraftImageMetadata() == [remainingTid: [image]]);
}

@("Migration 39 adds draft image storage to an existing version 39 database")
unittest
{
	import ae.sys.database : selectValue;
	import std.path : buildPath;

	auto scratch = TestDir("db");
	auto path = buildPath(scratch.path, "fixture.sqlite");
	int tid;
	{
		auto legacy = Persistence(path, Durability.fast);
		tid = legacy.createTask("workspace", "/project");
		legacy.setTitle(tid, "Existing task");
		removeVirtualTaskSchema(legacy);
		dropDraftImageSchema(legacy);
		legacy.db.db.exec("PRAGMA user_version = 39;");
	}

	auto migrated = Persistence(path, Durability.fast);
	assert(migrated.db.stmt!"PRAGMA user_version".iterate().selectValue!int == 53);
	auto tasks = migrated.loadTasks();
	assert(tasks.length == 1 && tasks[0].tid == tid && tasks[0].title == "Existing task");
	assert(migrated.loadDraftImageMetadata().length == 0);

	auto image = DraftImage("draft", "draft.png", "image/png");
	migrated.addDraftImage(tid, image.id, image.name, image.media_type, [1]);
	assert(migrated.loadDraftImageMetadata() == [tid: [image]]);
}

@("Migration 40 repairs the legacy task type default and existing importable tasks")
unittest
{
	import ae.sys.database : selectValue;
	import std.path : buildPath;

	auto scratch = TestDir("db");
	auto path = buildPath(scratch.path, "fixture.sqlite");
	{
		auto fixture = Persistence(path, Durability.fast);
		removeVirtualTaskSchema(fixture);
		fixture.db.db.exec("PRAGMA writable_schema = ON;" ~
			"UPDATE sqlite_master SET sql = replace(sql, " ~
			"'task_type TEXT NOT NULL DEFAULT ''blank''', 'task_type TEXT NOT NULL DEFAULT ''conversation''') " ~
			"WHERE type = 'table' AND name = 'tasks';" ~
			"PRAGMA writable_schema = OFF;" ~
			"PRAGMA user_version = 40;");
	}
	// Reopen so SQLite reads the legacy default from the rewritten catalog.
	int importableTid, conversationTid;
	{
		auto legacy = Database(path);
		assert(legacy.stmt!"SELECT dflt_value FROM pragma_table_info('tasks') WHERE name = 'task_type'"
			.iterate().selectValue!string == "'conversation'");
		legacy.db.exec("INSERT INTO tasks (status, agent_session_id, native_driver, native_profile_root) " ~
			"VALUES ('importable', 'offered-session', 'codex', '/profile');");
		importableTid = cast(int) legacy.db.lastInsertRowID;
		legacy.db.exec("INSERT INTO tasks (status, agent_session_id) VALUES ('completed', 'completed-session');");
		conversationTid = cast(int) legacy.db.lastInsertRowID;
	}
	{
		auto migrated = Persistence(path, Durability.fast);
		assert(migrated.db.stmt!"PRAGMA user_version".iterate().selectValue!int == 53);
		auto taskType = migrated.db.stmt!"SELECT task_type FROM tasks WHERE tid = ?";
		assert(taskType.iterate(importableTid).selectValue!string == "blank");
		assert(taskType.iterate(conversationTid).selectValue!string == "conversation");
		auto newTid = migrated.createTask();
		assert(taskType.iterate(newTid).selectValue!string == "blank");
		assert(migrated.db.stmt!"PRAGMA integrity_check".iterate().selectValue!string == "ok");
	}
	auto reopened = Persistence(path, Durability.fast);
	assert(reopened.db.stmt!"SELECT dflt_value FROM pragma_table_info('tasks') WHERE name = 'task_type'"
		.iterate().selectValue!string == "'blank'");
}

@("Draft image sequence survives removal and reopening")
unittest
{
	import std.path : buildPath;

	auto scratch = TestDir("db");
	auto path = buildPath(scratch.path, "draft-image-seq.sqlite");
	int tid;
	long lastSeq;
	{
		auto persistence = Persistence(path, Durability.fast);
		tid = persistence.createTask();
		lastSeq = persistence.addDraftImage(tid, "first", "first.png", "image/png", [1]);
		persistence.removeDraftImages(tid, ["first"]);
		assert(persistence.draftImageSequence() == lastSeq);
	}
	auto reopened = Persistence(path, Durability.fast);
	assert(reopened.draftImageSequence() == lastSeq);
	auto nextSeq = reopened.addDraftImage(tid, "second", "second.png", "image/png", [2]);
	assert(nextSeq > lastSeq && reopened.draftImageSequence() == nextSeq);
}

unittest // Resource identities leave existing sibling tasks unkeyed.
{
	import std.path : buildPath;

	auto scratch = TestDir("a");
	auto path = buildPath(scratch.path, "cydo-resource-migration.sqlite");
	{
		auto legacy = Persistence(path, Durability.fast);
		auto parent = legacy.createTask();
		foreach (title; ["First", "Second"])
		{
			auto child = legacy.createTask();
			legacy.setTitle(child, title);
			legacy.db.stmt!"UPDATE tasks SET parent_tid = ? WHERE tid = ?".exec(parent, child);
		}
		removeVirtualTaskSchema(legacy);
		legacy.db.db.exec("PRAGMA user_version = 41;");
	}

	auto persistence = Persistence(path, Durability.fast);
	int[] tids;
	string[] titles;
	foreach (int tid, string title, bool emptyResource;
		persistence.db.stmt!("SELECT tid, title, resource_kind IS '' AND resource_id IS '' " ~
			"FROM tasks WHERE parent_tid = 1 ORDER BY tid").iterate())
	{
		assert(emptyResource);
		tids ~= tid;
		titles ~= title;
	}
	assert(tids == [2, 3]);
	assert(titles == ["First", "Second"]);
}

unittest // Reallocating a resource returns its original task and preserves its metadata.
{
	auto persistence = Persistence(":memory:", Durability.fast);
	auto owner = persistence.createTask("workspace", "project", "codex");
	auto parent = persistence.createTask();
	auto tid = persistence.allocateResourceTask(owner, parent, "review", "42", "resource", "Review 42", "completed", 100, 200);
	assert(persistence.allocateResourceTask(owner, parent, "review", "42", "resource", "New title", "pending", 300, 400) == tid);

	auto rows = persistence.loadTasks();
	assert(rows.length == 3);
	import std.algorithm : find;
	auto resource = rows.find!(row => row.tid == tid);
	assert(resource.length != 0);
	auto row = resource[0];
	assert(row.parentTid == parent && row.resourceKind == "review" && row.resourceId == "42");
	assert(row.relationType == "resource" && row.title == "Review 42" && row.status == "completed");
	assert(row.workspace == "workspace" && row.projectPath == "project" && row.agentName == "codex");
}

unittest // SQLite rejects duplicate resource identities even outside the allocation API.
{
	import ae.sys.sqlite3 : SQLiteException;
	import etc.c.sqlite3 : SQLITE_CONSTRAINT;
	import std.exception : collectException;

	auto persistence = Persistence(":memory:", Durability.fast);
	auto parent = persistence.createTask();
	auto insert = persistence.db.stmt!("INSERT INTO tasks (parent_tid, resource_kind, resource_id) " ~
		"VALUES (?, 'review', '42')");
	insert.exec(parent);
	auto failure = collectException!SQLiteException(insert.exec(parent));
	assert(failure !is null && failure.code == SQLITE_CONSTRAINT);
}

unittest
{
	import std.algorithm.sorting : sort;
	import std.file : remove, tempDir;
	import std.path : buildPath;
	import std.uuid : randomUUID;

	auto scratch = TestDir("a");
	auto dbPath = buildPath(scratch.path, "cydo-codex-owner-migration.sqlite");
	{
		auto legacy = Database(dbPath);
		legacy.db.exec(sessionMetaCacheSchema);
		legacy.db.exec("INSERT INTO session_meta_cache VALUES " ~
			"('codex', '/profiles/one', 'same-id', 1, '/workspace', 'Codex session', 1), " ~
			"('claude', '/profiles/one', 'same-id', 2, '/workspace', 'Claude session', 1), " ~
			"('copilot', '/profiles/one', 'same-id', 3, '/workspace', 'Copilot session', 0);");
		legacy.db.exec("CREATE TABLE tasks (tid INTEGER PRIMARY KEY, created_at INTEGER, last_active INTEGER, resource_kind TEXT NOT NULL DEFAULT '', status TEXT, yield_gates_nagged INTEGER NOT NULL DEFAULT 0); CREATE TABLE draft_images (tid INTEGER NOT NULL); PRAGMA user_version = 42;");
	}
	scope (exit) remove(dbPath);

	auto persistence = Persistence(dbPath, Durability.fast);
	int userVersion;
	foreach (int value; persistence.db.stmt!"PRAGMA user_version".iterate())
		userVersion = value;
	assert(userVersion == 53);

	auto rows = persistence.loadSessionMetaCache();
	rows.sort!((a, b) => a.driverName < b.driverName);
	assert(rows == [
		Persistence.CacheRow("claude", "/profiles/one", "same-id", 2, "/workspace", "Claude session", true, ""),
		Persistence.CacheRow("copilot", "/profiles/one", "same-id", 3, "/workspace", "Copilot session", false, ""),
	]);
}

@("Pause defaults to false and persists across reopen on fresh and upgraded databases")
unittest
{
	import std.path : buildPath;

	foreach (upgrade; [false, true])
	{
		auto scratch = TestDir("paused-task-db");
		auto path = buildPath(scratch.path, "fixture.sqlite");
		int tid;
		{
			auto fixture = Persistence(path, Durability.fast);
			if (upgrade)
				fixture.db.db.exec("DROP TRIGGER condition_waits_task_delete;" ~
					"DROP TRIGGER condition_waits_sleep_end;" ~
					"DROP TRIGGER condition_waits_sleep_requires_row;" ~
					"DROP TABLE condition_waits;");
			tid = fixture.createTask("workspace", "/project");
			if (upgrade)
			{
				removeOutboxSchema(fixture);
				fixture.db.db.exec("ALTER TABLE tasks DROP COLUMN paused; PRAGMA user_version = 43;");
			}
		}
		{
			auto persistence = Persistence(path, Durability.fast);
			auto tasks = persistence.loadTasks();
			assert(tasks.length == 1 && tasks[0].tid == tid && !tasks[0].paused);
			persistence.setTaskPaused(tid, true);
		}
		{
			auto persistence = Persistence(path, Durability.fast);
			assert(persistence.loadTasks()[0].paused);
			persistence.setTaskPaused(tid, false);
		}
		assert(!Persistence(path, Durability.fast).loadTasks()[0].paused);
	}
}

@("Migration 44 resets discovery-time timestamps of Claude virtual tasks only")
unittest
{
	import std.algorithm : find;
	import std.path : buildPath;

	auto scratch = TestDir("migration44");
	auto dbPath = buildPath(scratch.path, "cydo-migration44.sqlite");
	int owner, subagent, preUndo, codexChild;
	{
		auto legacy = Persistence(dbPath, Durability.fast);
		owner = legacy.createTask("local", "/repo", "claude");
		legacy.setCreatedAt(owner, 1000);
		legacy.setLastActive(owner, 2000);
		subagent = legacy.allocateResourceTask(owner, owner, "claude_subagent", "sub-1",
			"native-subagent", "Sub", "completed", 3000, 4000, "tool-1");
		preUndo = legacy.allocateResourceTask(owner, owner, "claude_pre_undo", "cut-1",
			"undo-backup", "Before undo", "completed", 5000, 6000);
		codexChild = legacy.allocateResourceTask(owner, owner, "codex_thread", "thread-1",
			"native-subagent", "Codex child", "completed", 7000, 8000);
		removeOutboxSchema(legacy);
		legacy.db.db.exec("DROP TRIGGER condition_waits_task_delete;" ~
			"DROP TRIGGER condition_waits_sleep_end;" ~
			"DROP TRIGGER condition_waits_sleep_requires_row;" ~
			"DROP TABLE condition_waits;" ~
			"PRAGMA user_version = 44;");
	}

	auto persistence = Persistence(dbPath, Durability.fast);
	int userVersion;
	foreach (int value; persistence.db.stmt!"PRAGMA user_version".iterate())
		userVersion = value;
	assert(userVersion == 53);

	auto rows = persistence.loadTasks();
	auto ownerRow = rows.find!(r => r.tid == owner)[0];
	auto subagentRow = rows.find!(r => r.tid == subagent)[0];
	auto preUndoRow = rows.find!(r => r.tid == preUndo)[0];
	auto codexRow = rows.find!(r => r.tid == codexChild)[0];
	assert(ownerRow.createdAt == 1000 && ownerRow.lastActive == 2000);
	assert(subagentRow.createdAt == 0 && subagentRow.lastActive == 0);
	assert(preUndoRow.createdAt == 0 && preUndoRow.lastActive == 0);
	assert(codexRow.createdAt == 7000 && codexRow.lastActive == 8000);
}

@("condition_waits triggers enforce sleeping invariants and loadConditionWaits round-trips")
unittest
{
	import std.exception : assertThrown;

	auto persistence = Persistence(":memory:", Durability.fast);
	auto tid1 = persistence.createTask("workspace", "/project");
	auto tid2 = persistence.createTask("workspace", "/project");

	// Updating to sleeping without a condition_waits row aborts.
	assertThrown!Exception(persistence.setStatus(tid1, "sleeping"));

	// Inserting a row allows transitioning to sleeping, and loadConditionWaits round-trips
	// both null timeout_seconds and recorded last_check JSON.
	persistence.insertConditionWait(tid1, "wait for marker", "test -e marker", 60,
		Nullable!long.init, 1_700_000_000_000L, true);
	persistence.setStatus(tid1, "sleeping");
	enum checkJson = `{"outcome":"unmet","finished_at":1700000060000,"exit_code":1,"output":"still waiting"}`;
	persistence.recordConditionCheck(tid1, 1_700_000_060_000L, 2, 1, checkJson);

	auto rows = persistence.loadConditionWaits();
	assert(rows.length == 1);
	assert(rows[0].tid == tid1);
	assert(rows[0].description == "wait for marker");
	assert(rows[0].command == "test -e marker");
	assert(rows[0].intervalSeconds == 60);
	assert(rows[0].timeoutSeconds.isNull);
	assert(rows[0].startedAt == 1_700_000_000_000L);
	assert(!rows[0].lastCheckAt.isNull && rows[0].lastCheckAt.get == 1_700_000_060_000L);
	assert(rows[0].checkCount == 2);
	assert(rows[0].consecutiveErrors == 1);
	assert(rows[0].lastCheckJson == checkJson);
	assert(rows[0].blocking);

	// Leaving sleeping deletes the condition_waits row.
	persistence.setStatus(tid1, "active");
	assert(persistence.loadConditionWaits().length == 0);

	// Deleting a sleeping task deletes its condition_waits row.
	persistence.insertConditionWait(tid2, "bounded wait", "true", 30,
		Nullable!long(3600), 1_700_000_100_000L, false);
	persistence.setStatus(tid2, "sleeping");
	rows = persistence.loadConditionWaits();
	assert(rows.length == 1 && !rows[0].timeoutSeconds.isNull && rows[0].timeoutSeconds.get == 3600);
	persistence.deleteTask(tid2);
	assert(persistence.loadConditionWaits().length == 0);
}

@("Schema version 47 preserves composer drafts and images and starts with an empty outbox")
unittest
{
	import ae.sys.database : selectValue;
	import std.path : buildPath;

	auto scratch = TestDir("outbox-migration");
	auto path = buildPath(scratch.path, "fixture.sqlite");
	auto image = DraftImage("composer", "draft.png", "image/png");
	int tid;
	{
		auto previous = Persistence(path, Durability.fast);
		tid = previous.createTask();
		previous.db.stmt!"UPDATE tasks SET draft = ? WHERE tid = ?".exec("Draft before upgrade", tid);
		previous.addDraftImage(tid, image.id, image.name, image.media_type, [1]);
		removeOutboxSchema(previous);
		previous.db.db.exec("PRAGMA user_version = 46;");
	}

	auto migrated = Persistence(path, Durability.fast);
	assert(migrated.db.stmt!"PRAGMA user_version".iterate().selectValue!int == 53);
	auto row = migrated.loadTasks()[0];
	assert(row.tid == tid && row.draft == "Draft before upgrade" && row.draftRev == 0);
	assert(migrated.loadDraftImageMetadata() == [tid: [image]]);
	assert(migrated.loadDraftImage(tid, image.id).get.data == [1]);
	assert(migrated.loadOutbox().length == 0);
}

@("Seeded task and fork inserts publish the draft and revision in the same SQLite write")
unittest
{
	auto persistence = Persistence(":memory:", Durability.fast);
	auto sourceTid = persistence.createTask("local", "/project");
	persistence.db.db.exec("CREATE TRIGGER check_seed_on_insert AFTER INSERT ON tasks " ~
		"WHEN NEW.draft != 'seed' OR NEW.draft_rev != 1 " ~
		"BEGIN SELECT RAISE(ABORT, 'Missing composer seed at insert'); END;");
	auto taskTid = persistence.createTask("local", "/project", draft: "seed");
	auto forkTid = createForkTask(persistence, sourceTid, "fork", "/project", "local", "Source",
		draft: "seed");
	foreach (row; persistence.loadTasks())
		if (row.tid == taskTid || row.tid == forkTid)
			assert(row.draft == "seed" && row.draftRev == 1);
}

@("Migration 49 keeps an existing sleeping wait as non-blocking")
unittest
{
	import ae.sys.database : selectValue;
	import std.path : buildPath;

	auto scratch = TestDir("blocking-wait-migration");
	auto path = buildPath(scratch.path, "cydo.sqlite");
	int tid;
	{
		auto previous = Persistence(path, Durability.fast);
		tid = previous.createTask("local");
		previous.setStatus(tid, "active");
		previous.insertConditionWait(tid, "marker", "test -e marker", 60, Nullable!long.init, 1000, false);
		previous.setStatus(tid, "sleeping");
		restoreYieldGateMask(previous);
		dropPlanUsageSchema(previous);
		previous.db.db.exec("ALTER TABLE condition_waits DROP COLUMN blocking; PRAGMA user_version = 49;");
	}

	auto migrated = Persistence(path, Durability.fast);
	assert(migrated.db.stmt!"PRAGMA user_version".iterate().selectValue!int == 53);
	assert(migrated.loadTasks()[0].status == "sleeping");
	auto rows = migrated.loadConditionWaits();
	assert(rows.length == 1 && rows[0].tid == tid && rows[0].command == "test -e marker" && !rows[0].blocking);
}

@("migration 48 preserves legacy output and stores the failure reason independently")
unittest
{
	import ae.sys.database : selectValue;

	import std.path : buildPath;

	auto scratch = TestDir("failure-text-migration");
	auto path = buildPath(scratch.path, "cydo.sqlite");
	int tid;
	{
		auto previous = Persistence(path, Durability.fast);
		tid = previous.createTask("local");
		previous.setStatus(tid, "failed");
		previous.setResultText(tid, "legacy report");
		restoreYieldGateMask(previous);
		dropPlanUsageSchema(previous);
		previous.db.db.exec("ALTER TABLE tasks DROP COLUMN failure_text;" ~
			"ALTER TABLE condition_waits DROP COLUMN blocking; PRAGMA user_version = 48;");
	}

	auto migrated = Persistence(path, Durability.fast);
	assert(migrated.db.stmt!"PRAGMA user_version".iterate().selectValue!int == 53);
	auto row = migrated.loadTasks()[0];
	assert(row.status == "failed" && row.resultText == "legacy report" && row.failureText == "");
	migrated.setLifecycleStatus(tid, "failed", "partial output", "agent error");
	row = migrated.loadTasks()[0];
	assert(row.status == "failed" && row.resultText == "partial output" && row.failureText == "agent error");
	migrated.setLifecycleStatus(tid, "alive", null, null);
	row = migrated.loadTasks()[0];
	assert(row.status == "alive" && row.resultText == "partial output" && row.failureText == "");
	migrated.setFailureText(tid, "launch error");
	assert(migrated.loadTasks()[0].failureText == "launch error");
	migrated.setFailureText(tid, null);
	assert(migrated.loadTasks()[0].failureText == "");
}

@("migration 50 adds empty plan usage history and preserves existing tasks")
unittest
{
	import ae.sys.database : selectValue;
	import std.path : buildPath;

	auto scratch = TestDir("plan-usage-migration");
	auto path = buildPath(scratch.path, "cydo.sqlite");
	int tid;
	{
		auto previous = Persistence(path, Durability.fast);
		tid = previous.createTask("local", "/project");
		restoreYieldGateMask(previous);
		dropPlanUsageSchema(previous);
		previous.db.db.exec("PRAGMA user_version = 50;");
	}

	auto migrated = Persistence(path, Durability.fast);
	assert(migrated.db.stmt!"PRAGMA user_version".iterate().selectValue!int == 53);
	assert(migrated.db.stmt!"SELECT count(*) FROM plan_usage_runs".iterate().selectValue!int == 0);
	assert(migrated.db.stmt!"SELECT count(*) FROM plan_usage_rows".iterate().selectValue!int == 0);
	assert(migrated.db.stmt!"SELECT count(*) FROM sqlite_schema WHERE type = 'index' AND name = 'plan_usage_runs_by_row'"
		.iterate().selectValue!int == 1);
	auto tasks = migrated.loadTasks();
	assert(tasks.length == 1 && tasks[0].tid == tid && tasks[0].projectPath == "/project");
}

@("Startup project paths include every distinct path from persisted tasks")
unittest
{
	import std.algorithm : sort;

	auto persistence = Persistence(":memory:", Durability.fast);
	persistence.createTask();
	persistence.createTask("main", "/active");
	persistence.createTask("main", "/active");
	persistence.setArchived(persistence.createTask("old-workspace", "/archived"), true);
	persistence.createImportableTask("/imported", "test", "codex",
		"/profile", "session", "Import", 12, 34);

	auto paths = persistence.loadTaskProjectPaths();
	assert(paths.sort.release == ["", "/active", "/archived", "/imported"]);
}

@("migration 51 adds token usage tables and preserves plan usage history")
unittest
{
	import ae.sys.database : selectValue;
	import std.path : buildPath;

	auto scratch = TestDir("token-usage-migration");
	auto path = buildPath(scratch.path, "cydo.sqlite");
	{
		auto previous = Persistence(path, Durability.fast);
		restoreYieldGateMask(previous);
		previous.db.db.exec("DROP TABLE token_usage_buckets; DROP TABLE token_usage_watermarks;" ~
			"INSERT INTO plan_usage_rows VALUES ('claude', 'five_hour', '5h', NULL, 'percent', 18000);" ~
			"INSERT INTO plan_usage_runs VALUES (1, 'claude', 'five_hour', 0, 300, 600, 40, 1800, 18000);" ~
			"PRAGMA user_version = 51;");
	}

	auto migrated = Persistence(path, Durability.fast);
	assert(migrated.db.stmt!"PRAGMA user_version".iterate().selectValue!int == 53);
	assert(migrated.db.stmt!"SELECT count(*) FROM token_usage_buckets".iterate().selectValue!int == 0);
	assert(migrated.db.stmt!"SELECT count(*) FROM token_usage_watermarks".iterate().selectValue!int == 0);
	assert(migrated.db.stmt!"SELECT label FROM plan_usage_rows WHERE row_id = 'five_hour'"
		.iterate().selectValue!string == "5h");
	auto runs = migrated.listPlanUsageRuns("claude", 0, 1000);
	assert(runs.length == 1 && runs[0].rowId == "five_hour");
	assert(runs[0].firstObservedAt == 300 && runs[0].lastObservedAt == 600);
	assert(runs[0].utilization.get == 40);
}
