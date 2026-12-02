module cydo.agent.drivers.agy_store;

/// Keeps Antigravity's (`agy`) private conversation store in step with the
/// transcript edits cydo makes for fork, undo, and message edit.
///
/// agy resumes a conversation from `antigravity-cli/conversations/<id>.db`,
/// not from the JSONL transcript cydo rewrites, and it offers no fork or
/// rewind outside its interactive TUI (`/fork` and `/rewind` are rejected in
/// print mode). What agy needs was established against agy 1.4.11 on
/// throwaway copies in an isolated `--gemini_dir` (2026-10-30):
///
/// - A copied store loads under a new id once `trajectory_meta.cascade_id`
///   names it; with the old id agy fails with "trajectory not found". Nothing
///   else needs rewriting: the source and the copy then run independently,
///   and agy writes the copy's `conversation_summaries` row itself on first
///   resume. Rewriting ids inside step blobs (an earlier approach) also
///   rewrote tool-output paths under `brain/<old id>/` to files that do not
///   exist, so blobs are left alone.
/// - agy numbers new steps after the highest remaining `steps.idx`, so a cut
///   deletes later steps together with the `gen_metadata` rows (packed step
///   indices in field 2) and `executor_metadata` rows (last step index in
///   field 3) that point past it.
/// - The model's context is rebuilt from `steps.step_payload`: rewriting the
///   user_input text (field 19: raw text in 19.2, text item in 19.3.1)
///   changes what the model sees on resume.
/// - A running agy holds an exclusive flock on `presence/<id>.lock` while the
///   conversation is open; writes here take the same lock and refuse to run
///   while another process holds it.
/// - agy only appends to `brain/<id>/.system_generated/logs/transcript*.jsonl`
///   and mirrors each file byte for byte into 102400-byte pieces under
///   `logs/chunks/<name>/`, so a rewritten transcript gets its pieces rebuilt.
///
/// Every store write validates the schema and the stored id first, runs in a
/// transaction, and is verified afterwards. In-place writes (undo, edit) keep
/// a `VACUUM INTO` snapshot until verification passes and restore it if the
/// write cannot be verified; a fork builds the new store in a temporary file
/// and only renames it into place once verified. The shared
/// `conversation_summaries.db`, which running agy processes write
/// concurrently, is never written.

import core.stdc.errno : errno, EWOULDBLOCK;
import core.sys.linux.sys.file : flock, LOCK_EX, LOCK_NB, LOCK_UN;
import core.sys.posix.fcntl : open, O_CLOEXEC, O_RDONLY;
import core.sys.posix.unistd : close;

import std.conv : to;
import std.file : DirEntry, dirEntries, exists, isFile, mkdirRecurse, read, readText,
	remove, rename, SpanMode, write;
import std.format : format;
import std.json : JSONType, parseJSON;
import std.logger : warningf;
import std.path : baseName, buildPath, dirName;
import std.string : fromStringz, lineSplitter, strip, toStringz;

import etc.c.sqlite3;

/// A store operation was refused or failed. Unless the message says
/// otherwise, the store is as it was before the call.
class AgyStoreException : Exception
{
	this(string msg, string file = __FILE__, size_t line = __LINE__) pure nothrow @safe
	{
		super(msg, file, line);
	}
}

/// Size of the pieces agy mirrors each transcript into under `logs/chunks/`.
enum size_t agyTranscriptChunkBytes = 102_400;

string agyStoreDbPath(string agyRoot, string conversationId)
{
	return buildPath(agyRoot, "conversations", conversationId ~ ".db");
}

/// Copy store `srcId` to a new store `dstId`, keeping steps up to and
/// including `maxKeptStep` (-1 keeps none). The source is only read, through
/// a consistent snapshot, so it may belong to a running session.
void forkAgyStore(string agyRoot, string srcId, string dstId, int maxKeptStep)
{
	requireConversationId(srcId);
	requireConversationId(dstId);
	if (srcId == dstId)
		throw new AgyStoreException("fork source and destination are the same conversation");

	auto srcPath = agyStoreDbPath(agyRoot, srcId);
	auto dstPath = agyStoreDbPath(agyRoot, dstId);
	if (!exists(srcPath))
		throw new AgyStoreException(format!"conversation %s has no Antigravity store at %s"(srcId, srcPath));
	foreach (suffix; ["", "-wal", "-shm", "-journal"])
		if (exists(dstPath ~ suffix))
			throw new AgyStoreException(format!"refusing to overwrite existing %s"(dstPath ~ suffix));

	auto tmpPath = dstPath ~ ".cydo-fork";
	removeStoreFiles(tmpPath); // left by an interrupted fork; never agy's
	scope (failure)
		removeStoreFiles(tmpPath);

	{
		auto src = Db.open(srcPath, SQLITE_OPEN_READONLY);
		requireStoreShape(src, srcId);
		if (maxKeptStep >= 0 && !stepExists(src, maxKeptStep))
			throw new AgyStoreException(format!"fork point step %d is not in the store of %s"(maxKeptStep, srcId));
		src.vacuumInto(tmpPath);
	}
	{
		auto db = Db.open(tmpPath, SQLITE_OPEN_READWRITE);
		// keep the copy in one file so the rename below carries all of it;
		// agy switches it back to WAL when it opens it
		db.exec("PRAGMA journal_mode=DELETE;");
		db.exec("BEGIN IMMEDIATE;");
		requireStoreShape(db, srcId);
		deleteStepsAfter(db, maxKeptStep);
		auto upd = db.prepare("UPDATE trajectory_meta SET cascade_id = ?;");
		upd.bindText(1, dstId);
		upd.run();
		rewriteTrajectoryBlobId(db, srcId, dstId);
		db.exec("COMMIT;");
		verifyStore(db, dstId, maxKeptStep);
	}
	rename(tmpPath, dstPath);
}

/// Remove every step after `maxKeptStep` (-1 removes all) from the store of
/// `id`, for undo, then run `afterCommit` (the caller's file writes that go
/// with it) while the conversation is still locked; if `afterCommit` throws,
/// the store is restored. Only `afterCommit` runs when the store has no later
/// steps or the conversation has no store.
void truncateAgyStore(string agyRoot, string id, int maxKeptStep, scope void delegate() afterCommit)
{
	requireConversationId(id);
	auto path = agyStoreDbPath(agyRoot, id);
	if (!exists(path))
		return afterCommit();

	auto lock = lockConversation(agyRoot, id);
	auto db = Db.open(path, SQLITE_OPEN_READWRITE);
	requireStoreShape(db, id);
	if (maxStoredStep(db) <= maxKeptStep)
		return afterCommit();
	if (maxKeptStep >= 0 && !stepExists(db, maxKeptStep))
		throw new AgyStoreException(format!"undo point step %d is not in the store of %s"(maxKeptStep, id));

	writeWithSnapshot(db, path, () {
		deleteStepsAfter(db, maxKeptStep);
	}, () {
		verifyStore(db, id, maxKeptStep);
	}, afterCommit);
}

/// Replace the text of the user message stored as step `stepIdx` of `id`,
/// then run `afterCommit` as for truncateAgyStore. Non-text items of the
/// message (attachments, mentions) are kept.
void editAgyUserInput(string agyRoot, string id, int stepIdx, string newText,
	scope void delegate() afterCommit)
{
	requireConversationId(id);
	auto path = agyStoreDbPath(agyRoot, id);
	if (!exists(path))
		throw new AgyStoreException(format!"conversation %s has no Antigravity store at %s"(id, path));

	auto lock = lockConversation(agyRoot, id);
	auto db = Db.open(path, SQLITE_OPEN_READWRITE);
	requireStoreShape(db, id);

	ubyte[] payload;
	{
		auto sel = db.prepare("SELECT step_type, step_payload FROM steps WHERE idx = ?;");
		sel.bindLong(1, stepIdx);
		if (!sel.step())
			throw new AgyStoreException(format!"step %d is not in the store of %s"(stepIdx, id));
		auto stepType = sel.columnLong(0);
		if (stepType != userInputStepType)
			throw new AgyStoreException(format!"step %d of %s is not a user message (step type %d)"(
				stepIdx, id, stepType));
		payload = sel.columnBlob(1);
	}
	auto patched = patchUserInputText(payload, newText);

	writeWithSnapshot(db, path, () {
		auto upd = db.prepare("UPDATE steps SET step_payload = ? WHERE idx = ?;");
		upd.bindBlob(1, patched);
		upd.bindLong(2, stepIdx);
		upd.run();
	}, () {
		verifyStore(db, id, int.max);
		auto sel = db.prepare("SELECT step_payload FROM steps WHERE idx = ?;");
		sel.bindLong(1, stepIdx);
		if (!sel.step() || userInputText(sel.columnBlob(0)) != newText)
			throw new AgyStoreException(format!"step %d of %s does not read back the edited text"(stepIdx, id));
	}, afterCommit);
}

/// Log a warning from a nothrow reader without letting the logger throw.
private void warnQuietly(string message) nothrow
{
	try
		warningf("agy: %s", message);
	catch (Exception) {}
}

/// Read the CLI model slug last recorded in `conversations/<id>.db`
/// (`gen_metadata` field 3.28 and `executor_metadata` field 10.1.28, as of agy
/// 1.4.10), setting `lastStep` to the step index of that record (-1 when
/// unknown). Returns empty when the store does not exist or has no recorded
/// model; a store that has generations but no readable model, or that cannot be
/// read, is reported, since the caller then falls back to the configured model
/// and a changed store layout would otherwise switch models silently.
string readAgyStoreLastModel(string agyRoot, string id, out int lastStep) nothrow
{
	lastStep = -1;
	if (agyRoot.length == 0)
		return "";
	try
	{
		requireConversationId(id);
		auto path = agyStoreDbPath(agyRoot, id);
		if (!exists(path) || !isFile(path))
			return "";
		auto db = Db.open(path, SQLITE_OPEN_READONLY);

		string bestModel;
		int bestStep = -1;
		bool sawMetadata;

		// each table on its own, so one unreadable table still leaves the other's answer
		try
		{
			auto sel = db.prepare("SELECT data FROM executor_metadata ORDER BY idx DESC LIMIT 1;");
			if (sel.step())
			{
				sawMetadata = true;
				auto blob = sel.columnBlob(0);
				auto model = pbNestedText(blob, [10, 1, 28]).strip();
				if (model.length > 0)
				{
					bestModel = model;
					bestStep = cast(int) executorMetadataStep(blob);
				}
			}
		}
		catch (Exception e)
			warnQuietly("cannot read executor_metadata of conversation " ~ id ~ ": " ~ e.msg);

		try
		{
			auto sel = db.prepare("SELECT data FROM gen_metadata ORDER BY idx DESC LIMIT 1;");
			if (sel.step())
			{
				sawMetadata = true;
				auto blob = sel.columnBlob(0);
				auto model = pbNestedText(blob, [3, 28]).strip();
				auto step = cast(int) genMetadataMaxStep(blob);
				if (model.length > 0 && (bestModel.length == 0 || step >= bestStep))
				{
					bestModel = model;
					if (step > bestStep)
						bestStep = step;
				}
			}
		}
		catch (Exception e)
			warnQuietly("cannot read gen_metadata of conversation " ~ id ~ ": " ~ e.msg);

		if (bestModel.length == 0 && sawMetadata)
			warnQuietly(format!"no model recorded in the generation metadata of %s; has agy's store layout changed?"(path));
		lastStep = bestStep;
		return bestModel;
	}
	catch (Exception e)
	{
		warnQuietly("cannot read the last model of conversation " ~ id ~ ": " ~ e.msg);
		lastStep = -1;
		return "";
	}
}

/// Read a map of `step_index -> model slug` across all recorded turns in
/// `conversations/<id>.db` for history replay. Returns null when unavailable.
string[int] readAgyStoreStepModels(string agyRoot, string id) nothrow
{
	if (agyRoot.length == 0)
		return null;
	try
	{
		requireConversationId(id);
		auto path = agyStoreDbPath(agyRoot, id);
		if (!exists(path) || !isFile(path))
			return null;
		auto db = Db.open(path, SQLITE_OPEN_READONLY);
		string[int] byStep;

		{
			auto sel = db.prepare("SELECT data FROM executor_metadata ORDER BY idx ASC;");
			while (sel.step())
			{
				auto blob = sel.columnBlob(0);
				auto model = pbNestedText(blob, [10, 1, 28]).strip();
				auto step = cast(int) executorMetadataStep(blob);
				if (model.length > 0 && step >= 0)
					byStep[step] = model;
			}
		}

		{
			auto sel = db.prepare("SELECT data FROM gen_metadata ORDER BY idx ASC;");
			while (sel.step())
			{
				auto blob = sel.columnBlob(0);
				auto model = pbNestedText(blob, [3, 28]).strip();
				if (model.length == 0)
					continue;
				foreach (step; genMetadataSteps(blob))
					if (step >= 0)
						byStep[step] = model;
			}
		}

		return byStep;
	}
	catch (Exception e)
	{
		warnQuietly("cannot read the per-step models of conversation " ~ id ~ ": " ~ e.msg);
		return null;
	}
}

// transcripts

/// Highest `step_index` in an agy transcript, or -1 when it has none.
int transcriptMaxStep(string content)
{
	int maxStep = -1;
	int lineNum = 0;
	foreach (line; content.lineSplitter)
	{
		lineNum++;
		auto step = transcriptLineStep(line, lineNum);
		if (step > maxStep)
			maxStep = step;
	}
	return maxStep;
}

/// The lines of an agy transcript up to the first one past `maxKeptStep`.
string transcriptPrefix(string content, int maxKeptStep)
{
	string output;
	int lineNum = 0;
	foreach (line; content.lineSplitter)
	{
		lineNum++;
		if (transcriptLineStep(line, lineNum) > maxKeptStep)
			break;
		if (line.strip().length > 0)
			output ~= line ~ "\n";
	}
	return output;
}

/// Apply `transform` to the transcript line of step `stepIdx`. Returns null
/// when the transcript has no such line.
string editTranscriptStep(string content, int stepIdx, scope string delegate(string) transform)
{
	string output;
	bool found;
	int lineNum = 0;
	foreach (line; content.lineSplitter)
	{
		lineNum++;
		if (line.strip().length == 0)
			continue;
		if (transcriptLineStep(line, lineNum) == stepIdx)
		{
			output ~= transform(line) ~ "\n";
			found = true;
		}
		else
			output ~= line ~ "\n";
	}
	return found ? output : null;
}

/// Atomically replace a transcript and rebuild its chunk mirror.
void writeAgyTranscript(string path, string content)
{
	mkdirRecurse(dirName(path));
	auto tmp = path ~ ".cydo-tmp";
	write(tmp, content);
	rename(tmp, path);
	rebuildTranscriptChunks(path);
}

/// Rebuild `logs/chunks/<name>/` so it mirrors the transcript at `path`
/// byte for byte, the way agy writes it.
void rebuildTranscriptChunks(string path)
{
	if (!exists(path))
		return;
	auto dir = buildPath(dirName(path), "chunks", baseName(path, ".jsonl"));
	auto content = cast(const(ubyte)[]) read(path);
	mkdirRecurse(dir);

	auto pieces = (content.length + agyTranscriptChunkBytes - 1) / agyTranscriptChunkBytes;
	foreach (i; 0 .. pieces)
	{
		auto start = i * agyTranscriptChunkBytes;
		auto end = start + agyTranscriptChunkBytes < content.length
			? start + agyTranscriptChunkBytes : content.length;
		auto piecePath = buildPath(dir, format!"%08d.jsonl"(i));
		write(piecePath ~ ".cydo-tmp", content[start .. end]);
		rename(piecePath ~ ".cydo-tmp", piecePath);
	}

	string[] stale;
	foreach (DirEntry entry; dirEntries(dir, SpanMode.shallow, false))
	{
		size_t index;
		try
			index = baseName(entry.name, ".jsonl").to!size_t;
		catch (Exception)
			continue;
		if (index >= pieces)
			stale ~= entry.name;
	}
	foreach (name; stale)
		remove(name);
}

private int transcriptLineStep(const(char)[] line, int lineNum)
{
	auto trimmed = line.strip();
	if (trimmed.length == 0)
		return -1;
	// agy writes every line as {"step_index":N,...} (all lines of every
	// transcript on this PC, agy 1.4.10); reading N directly spares a full JSON
	// parse per line on cydo's event loop, and anything else takes the parse
	enum prefix = `{"step_index":`;
	if (trimmed.length > prefix.length && trimmed[0 .. prefix.length] == prefix)
	{
		size_t i = prefix.length;
		long value;
		while (i < trimmed.length && trimmed[i] >= '0' && trimmed[i] <= '9' && value <= int.max)
			value = value * 10 + (trimmed[i++] - '0');
		if (i > prefix.length && i < trimmed.length && (trimmed[i] == ',' || trimmed[i] == '}')
			&& value <= int.max && trimmed[$ - 1] == '}')
			return cast(int) value;
	}
	try
	{
		auto j = parseJSON(trimmed);
		if (j.type == JSONType.object)
			if (auto v = "step_index" in j.object)
				if (v.type == JSONType.integer)
					return cast(int) v.integer;
	}
	catch (Exception e)
		throw new AgyStoreException(format!"transcript line %d is not valid JSON: %s"(lineNum, e.msg));
	return -1;
}

// store checks and writes

private enum long userInputStepType = 14;

private struct TableColumns
{
	string table;
	string[] columns;
}

private immutable TableColumns[] requiredSchema = [
	TableColumns("trajectory_meta", ["trajectory_id", "cascade_id"]),
	TableColumns("steps", ["idx", "step_type", "step_payload"]),
	TableColumns("gen_metadata", ["idx", "data"]),
	TableColumns("executor_metadata", ["idx", "data"]),
];

/// Refuse stores whose layout differs from the one these writes were built
/// against, or whose single trajectory is not the expected conversation.
private void requireStoreShape(ref Db db, string expectedId)
{
	foreach (ref t; requiredSchema)
	{
		bool[string] present;
		auto info = db.prepare("PRAGMA table_info(" ~ t.table ~ ");");
		while (info.step())
			present[info.columnText(1)] = true;
		foreach (column; t.columns)
			if (column !in present)
				throw new AgyStoreException(format!"unexpected Antigravity store layout in %s: %s.%s is missing"(
					db.path, t.table, column));
	}

	auto meta = db.prepare("SELECT cascade_id FROM trajectory_meta;");
	string[] ids;
	while (meta.step())
		ids ~= meta.columnText(0);
	if (ids.length != 1 || ids[0] != expectedId)
		throw new AgyStoreException(format!"store %s holds trajectory %s, expected exactly %s"(
			db.path, ids, expectedId));
}

private void verifyStore(ref Db db, string expectedId, int maxKeptStep)
{
	auto check = db.prepare("PRAGMA quick_check;");
	if (!check.step() || check.columnText(0) != "ok")
		throw new AgyStoreException(format!"integrity check failed for %s"(db.path));
	requireStoreShape(db, expectedId);
	if (maxKeptStep != int.max && maxStoredStep(db) != maxKeptStep)
		throw new AgyStoreException(format!"store %s ends at step %d, expected %d"(
			db.path, maxStoredStep(db), maxKeptStep));
}

/// Point a forked copy's trajectory metadata blob at its own id; a store
/// without the table (older agy) has nothing to rewrite.
private void rewriteTrajectoryBlobId(ref Db db, string srcId, string dstId)
{
	{
		auto exists_ = db.prepare(
			"SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'trajectory_metadata_blob';");
		if (!exists_.step())
			return;
	}
	string[] ids;
	ubyte[][] blobs;
	{
		auto sel = db.prepare("SELECT id, data FROM trajectory_metadata_blob;");
		while (sel.step())
		{
			ids ~= sel.columnText(0);
			blobs ~= sel.columnBlob(1);
		}
	}
	auto upd = db.prepare("UPDATE trajectory_metadata_blob SET data = ? WHERE id = ?;");
	foreach (i, id; ids)
	{
		upd.reset();
		upd.bindBlob(1, withConversationIdReplaced(blobs[i], srcId, dstId));
		upd.bindText(2, id);
		upd.run();
	}
}

private bool stepExists(ref Db db, int stepIdx)
{
	auto sel = db.prepare("SELECT 1 FROM steps WHERE idx = ?;");
	sel.bindLong(1, stepIdx);
	return sel.step();
}

private long maxStoredStep(ref Db db)
{
	auto sel = db.prepare("SELECT coalesce(max(idx), -1) FROM steps;");
	sel.step();
	return sel.columnLong(0);
}

private void deleteStepsAfter(ref Db db, int maxKeptStep)
{
	{
		auto del = db.prepare("DELETE FROM steps WHERE idx > ?;");
		del.bindLong(1, maxKeptStep);
		del.run();
	}
	cutGenMetadataAfter(db, maxKeptStep);
	deleteMetadataAfter(db, "executor_metadata", maxKeptStep, &executorMetadataStep);
}

/// Drop the gen_metadata rows of generations after `maxKeptStep` and trim
/// the step list of a row that straddles the cut. A row with an empty step
/// list (a generation that produced no step, such as a failed one; seen both
/// mid-conversation and as the last row) belongs right after the steps of
/// the row before it, so it goes when that position is cut.
private void cutGenMetadataAfter(ref Db db, int maxKeptStep)
{
	long[] doomed;
	long[] trimmedIdx;
	ubyte[][] trimmedData;
	{
		long previousMax = -1;
		auto sel = db.prepare("SELECT idx, data FROM gen_metadata ORDER BY idx;");
		while (sel.step())
		{
			auto data = sel.columnBlob(1);
			auto steps = genMetadataSteps(data);
			if (steps.length == 0)
			{
				if (previousMax + 1 > maxKeptStep)
					doomed ~= sel.columnLong(0);
				continue;
			}
			long rowMax = -1;
			int[] kept;
			foreach (step; steps)
			{
				if (step > rowMax)
					rowMax = step;
				if (step <= maxKeptStep)
					kept ~= step;
			}
			previousMax = rowMax;
			if (kept.length == 0)
				doomed ~= sel.columnLong(0);
			else if (kept.length < steps.length)
			{
				trimmedIdx ~= sel.columnLong(0);
				trimmedData ~= withGenMetadataSteps(data, kept);
			}
		}
	}
	{
		auto del = db.prepare("DELETE FROM gen_metadata WHERE idx = ?;");
		foreach (idx; doomed)
		{
			del.reset();
			del.bindLong(1, idx);
			del.run();
		}
	}
	// agy keeps the blob's length in `size` beside it (equal on every row checked)
	bool hasSize;
	{
		auto info = db.prepare("PRAGMA table_info(gen_metadata);");
		while (info.step())
			if (info.columnText(1) == "size")
				hasSize = true;
	}
	auto upd = db.prepare(hasSize
		? "UPDATE gen_metadata SET data = ?1, size = length(?1) WHERE idx = ?2;"
		: "UPDATE gen_metadata SET data = ?1 WHERE idx = ?2;");
	foreach (i, idx; trimmedIdx)
	{
		upd.reset();
		upd.bindBlob(1, trimmedData[i]);
		upd.bindLong(2, idx);
		upd.run();
	}
}

private void deleteMetadataAfter(ref Db db, string table, int maxKeptStep,
	long function(const(ubyte)[]) stepOf)
{
	long[] doomed;
	{
		auto sel = db.prepare("SELECT idx, data FROM " ~ table ~ ";");
		while (sel.step())
			if (stepOf(sel.columnBlob(1)) > maxKeptStep)
				doomed ~= sel.columnLong(0);
	}
	auto del = db.prepare("DELETE FROM " ~ table ~ " WHERE idx = ?;");
	foreach (idx; doomed)
	{
		del.reset();
		del.bindLong(1, idx);
		del.run();
	}
}

/// Run `modify` in a transaction on the live store, keeping a snapshot until
/// `verify` and then `afterCommit` pass; restore the snapshot if any throws.
private void writeWithSnapshot(ref Db db, string path, scope void delegate() modify,
	scope void delegate() verify, scope void delegate() afterCommit)
{
	auto snapshot = path ~ ".cydo-snapshot";
	removeStoreFiles(snapshot);
	db.vacuumInto(snapshot);

	try
	{
		db.exec("BEGIN IMMEDIATE;");
		modify();
		db.exec("COMMIT;");
		verify();
		afterCommit();
	}
	catch (Exception e)
	{
		db.rollbackQuietly();
		try
			db.restoreFrom(snapshot);
		catch (Exception restoreError)
			throw new AgyStoreException(format!"%s; restoring %s also failed (%s), snapshot kept at %s"(
				e.msg, path, restoreError.msg, snapshot));
		removeStoreFiles(snapshot);
		throw new AgyStoreException(e.msg ~ " (store restored)");
	}
	// the write succeeded; a leftover snapshot is only clutter, removed on the next write
	try
		removeStoreFiles(snapshot);
	catch (Exception e)
		warningf("agy: could not remove the store snapshot %s: %s", snapshot, e.msg);
}

private void removeStoreFiles(string path)
{
	foreach (suffix; ["", "-wal", "-shm", "-journal"])
		if (exists(path ~ suffix))
			remove(path ~ suffix);
}

/// Refuse anything but a canonical conversation id, so ids never reach a
/// path as anything else.
void requireConversationId(string id)
{
	import std.ascii : isHexDigit;

	bool ok = id.length == 36;
	foreach (i, c; id)
	{
		if (!ok)
			break;
		ok = (i == 8 || i == 13 || i == 18 || i == 23) ? c == '-' : isHexDigit(c);
	}
	if (!ok)
		throw new AgyStoreException(format!"%(%s%) is not an Antigravity conversation id"([id]));
}

// presence lock

private struct PresenceLock
{
	int fd = -1;

	@disable this(this);

	~this()
	{
		if (fd >= 0)
		{
			flock(fd, LOCK_UN);
			close(fd);
		}
	}
}

/// Take agy's own presence lock so no agy process opens the conversation
/// while its store is rewritten; refuse when one already has it open.
private PresenceLock lockConversation(string agyRoot, string id)
{
	PresenceLock lock;
	auto path = buildPath(agyRoot, "presence", id ~ ".lock");
	if (!exists(path))
		return lock; // agy never opened it here, so no process can hold it
	lock.fd = open(path.toStringz, O_RDONLY | O_CLOEXEC);
	if (lock.fd < 0)
		throw new AgyStoreException(format!"cannot open %s (errno %d)"(path, errno));
	if (flock(lock.fd, LOCK_EX | LOCK_NB) != 0)
	{
		auto err = errno;
		close(lock.fd);
		lock.fd = -1;
		if (err == EWOULDBLOCK)
			throw new AgyStoreException(format!"conversation %s is open in a running Antigravity process; close it and retry"(id));
		throw new AgyStoreException(format!"cannot lock %s (errno %d)"(path, err));
	}
	return lock;
}

// sqlite

private struct Db
{
	sqlite3* handle;
	string path;

	@disable this(this);

	static Db open(string path, int flags)
	{
		Db db;
		db.path = path;
		auto rc = sqlite3_open_v2(path.toStringz, &db.handle, flags, null);
		if (rc != SQLITE_OK)
		{
			auto msg = db.handle !is null
				? sqlite3_errmsg(db.handle).fromStringz.idup
				: sqlite3_errstr(rc).fromStringz.idup;
			throw new AgyStoreException(format!"cannot open %s: %s"(path, msg));
		}
		sqlite3_busy_timeout(db.handle, 5000);
		return db;
	}

	~this()
	{
		if (handle !is null)
			sqlite3_close(handle);
	}

	string lastError()
	{
		return sqlite3_errmsg(handle).fromStringz.idup;
	}

	void exec(string sql)
	{
		char* err;
		if (sqlite3_exec(handle, sql.toStringz, null, null, &err) != SQLITE_OK)
		{
			auto msg = err !is null ? err.fromStringz.idup : lastError();
			if (err !is null)
				sqlite3_free(err);
			throw new AgyStoreException(format!"%s on %s: %s"(sql, path, msg));
		}
	}

	Stmt prepare(string sql)
	{
		Stmt stmt;
		stmt.db = &this;
		if (sqlite3_prepare_v2(handle, sql.ptr, cast(int) sql.length, &stmt.handle, null) != SQLITE_OK)
			throw new AgyStoreException(format!"cannot prepare %s on %s: %s"(sql, path, lastError()));
		return stmt;
	}

	/// Consistent copy of the whole store, including frames still in its WAL.
	void vacuumInto(string target)
	{
		auto stmt = prepare("VACUUM INTO ?;");
		stmt.bindText(1, target);
		stmt.run();
		if (!exists(target))
			throw new AgyStoreException(format!"VACUUM INTO %s reported success but wrote nothing"(target));
	}

	void rollbackQuietly()
	{
		if (!sqlite3_get_autocommit(handle))
			sqlite3_exec(handle, "ROLLBACK;", null, null, null);
	}

	/// Overwrite this store with the store at `source`.
	void restoreFrom(string source)
	{
		auto src = Db.open(source, SQLITE_OPEN_READONLY);
		auto backup = sqlite3_backup_init(handle, "main", src.handle, "main");
		if (backup is null)
			throw new AgyStoreException(format!"cannot restore %s: %s"(path, lastError()));
		auto rc = sqlite3_backup_step(backup, -1);
		auto finishRc = sqlite3_backup_finish(backup);
		if (rc != SQLITE_DONE || finishRc != SQLITE_OK)
			throw new AgyStoreException(format!"cannot restore %s: %s"(path, lastError()));
	}
}

private struct Stmt
{
	sqlite3_stmt* handle;
	Db* db;

	@disable this(this);

	~this()
	{
		if (handle !is null)
			sqlite3_finalize(handle);
	}

	private void check(int rc)
	{
		if (rc != SQLITE_OK)
			throw new AgyStoreException(format!"cannot bind a value on %s: %s"(db.path, db.lastError()));
	}

	void bindLong(int index, long value)
	{
		check(sqlite3_bind_int64(handle, index, value));
	}

	void bindText(int index, string value)
	{
		check(sqlite3_bind_text(handle, index, value.length ? value.ptr : "".ptr,
			cast(int) value.length, SQLITE_TRANSIENT));
	}

	void bindBlob(int index, const(ubyte)[] value)
	{
		static immutable ubyte[1] empty;
		check(sqlite3_bind_blob(handle, index, value.length ? value.ptr : empty.ptr,
			cast(int) value.length, SQLITE_TRANSIENT));
	}

	/// Advance; true when a row is available.
	bool step()
	{
		auto rc = sqlite3_step(handle);
		if (rc == SQLITE_ROW)
			return true;
		if (rc == SQLITE_DONE)
			return false;
		throw new AgyStoreException(format!"statement failed on %s: %s"(db.path, db.lastError()));
	}

	/// Execute a statement that returns no rows.
	void run()
	{
		while (step()) {}
	}

	void reset()
	{
		sqlite3_reset(handle);
		sqlite3_clear_bindings(handle);
	}

	long columnLong(int column)
	{
		return sqlite3_column_int64(handle, column);
	}

	string columnText(int column)
	{
		auto ptr = sqlite3_column_text(handle, column);
		auto len = sqlite3_column_bytes(handle, column);
		if (ptr is null || len <= 0)
			return "";
		return (cast(const(char)*) ptr)[0 .. len].idup;
	}

	ubyte[] columnBlob(int column)
	{
		auto ptr = sqlite3_column_blob(handle, column);
		auto len = sqlite3_column_bytes(handle, column);
		if (ptr is null || len <= 0)
			return null;
		return (cast(const(ubyte)*) ptr)[0 .. len].dup;
	}
}

// protobuf: just enough of the wire format to read step references and to
// rewrite the user_input text, failing loudly on anything malformed

private struct PbField
{
	uint number;
	uint wireType;
	ulong varint;
	const(ubyte)[] payload; /// length-delimited body
	const(ubyte)[] raw; /// the whole field, tag included
}

private PbField[] pbParse(const(ubyte)[] buf)
{
	PbField[] fields;
	size_t pos;
	while (pos < buf.length)
	{
		auto start = pos;
		PbField f;
		auto tag = pbVarint(buf, pos);
		f.number = cast(uint) (tag >> 3);
		f.wireType = cast(uint) (tag & 7);
		if (f.wireType == 0)
			f.varint = pbVarint(buf, pos);
		else if (f.wireType == 1 || f.wireType == 5)
		{
			size_t width = f.wireType == 1 ? 8 : 4;
			if (buf.length - pos < width)
				throw new AgyStoreException("truncated protobuf field");
			pos += width;
		}
		else if (f.wireType == 2)
		{
			auto len = pbVarint(buf, pos);
			if (len > buf.length - pos)
				throw new AgyStoreException("truncated protobuf field");
			f.payload = buf[pos .. pos + cast(size_t) len];
			pos += cast(size_t) len;
		}
		else
			throw new AgyStoreException(format!"unsupported protobuf wire type %d"(f.wireType));
		f.raw = buf[start .. pos];
		fields ~= f;
	}
	return fields;
}

private ulong pbVarint(const(ubyte)[] buf, ref size_t pos)
{
	ulong value;
	for (uint shift = 0; shift < 64; shift += 7)
	{
		if (pos >= buf.length)
			throw new AgyStoreException("truncated protobuf varint");
		auto b = buf[pos++];
		value |= cast(ulong) (b & 0x7F) << shift;
		if ((b & 0x80) == 0)
			return value;
	}
	throw new AgyStoreException("overlong protobuf varint");
}

private void pbAppendVarint(ref ubyte[] dst, ulong value) pure @safe
{
	while (value >= 0x80)
	{
		dst ~= cast(ubyte) ((value & 0x7F) | 0x80);
		value >>= 7;
	}
	dst ~= cast(ubyte) value;
}

private void pbAppendBytes(ref ubyte[] dst, uint number, const(ubyte)[] body) pure @safe
{
	pbAppendVarint(dst, (cast(ulong) number << 3) | 2);
	pbAppendVarint(dst, body.length);
	dst ~= body;
}

/// All step indices a gen_metadata row covers (field 2, varint or packed).
private int[] genMetadataSteps(const(ubyte)[] data)
{
	int[] steps;
	foreach (ref f; pbParse(data))
	{
		if (f.number != 2)
			continue;
		if (f.wireType == 0)
		{
			steps ~= cast(int) f.varint;
			continue;
		}
		if (f.wireType != 2)
			throw new AgyStoreException("unexpected gen_metadata step list encoding");
		size_t pos;
		while (pos < f.payload.length)
			steps ~= cast(int) pbVarint(f.payload, pos);
	}
	return steps;
}

/// A gen_metadata row with its step list (field 2) replaced by `steps`,
/// packed, in the place of the first field 2; other fields kept byte for byte.
private ubyte[] withGenMetadataSteps(const(ubyte)[] data, const(int)[] steps)
{
	ubyte[] packed;
	foreach (step; steps)
		pbAppendVarint(packed, cast(ulong) step);
	ubyte[] rebuilt;
	bool wrote;
	foreach (ref f; pbParse(data))
	{
		if (f.number != 2)
		{
			rebuilt ~= f.raw;
			continue;
		}
		if (!wrote)
		{
			pbAppendBytes(rebuilt, 2, packed);
			wrote = true;
		}
	}
	if (!wrote)
		throw new AgyStoreException("gen_metadata row has no step list to trim");
	return rebuilt;
}

/// The trajectory metadata blob with every top-level string field equal to
/// `fromId` (field 6 holds the conversation id in agy 1.4.10) set to `toId`.
private ubyte[] withConversationIdReplaced(const(ubyte)[] data, string fromId, string toId)
{
	ubyte[] rebuilt;
	foreach (ref f; pbParse(data))
	{
		if (f.wireType == 2 && f.payload == cast(const(ubyte)[]) fromId)
			pbAppendBytes(rebuilt, f.number, cast(const(ubyte)[]) toId);
		else
			rebuilt ~= f.raw;
	}
	return rebuilt;
}

/// Highest step index a gen_metadata row covers (packed field 2), or -1.
private long genMetadataMaxStep(const(ubyte)[] data)
{
	long maxStep = -1;
	foreach (v; genMetadataSteps(data))
		if (v > maxStep)
			maxStep = v;
	return maxStep;
}

/// Traverse nested length-delimited submessages along `fieldPath` and return
/// the final string field, or empty when any hop is absent.
private string pbNestedText(const(ubyte)[] buf, scope const(uint)[] fieldPath)
{
	const(ubyte)[] cur = buf;
	foreach (i, target; fieldPath)
	{
		bool matched;
		foreach (ref f; pbParse(cur))
		{
			if (f.number == target && f.wireType == 2)
			{
				if (i + 1 == fieldPath.length)
					return (cast(const(char)[]) f.payload).idup;
				cur = f.payload;
				matched = true;
				break;
			}
		}
		if (!matched)
			return "";
	}
	return "";
}

/// Last step index an executor_metadata row covers (field 3), or -1.
private long executorMetadataStep(const(ubyte)[] data)
{
	foreach (ref f; pbParse(data))
		if (f.number == 3 && f.wireType == 0)
			return cast(long) f.varint;
	return -1;
}

private enum uint userInputField = 19;
private enum uint userInputRawText = 2;
private enum uint userInputItem = 3;
private enum uint itemText = 1;

/// The text of a user_input step payload: the raw text (19.2) when present,
/// else the first text-only item (19.3.1). Messages cydo sends often carry
/// only the item (seen in agy 1.4.10 stores: step field 4 = 5).
private string userInputText(const(ubyte)[] payload)
{
	foreach (ref f; pbParse(payload))
	{
		if (f.number != userInputField || f.wireType != 2)
			continue;
		string itemText_;
		bool haveItem;
		foreach (ref sub; pbParse(f.payload))
		{
			if (sub.number == userInputRawText && sub.wireType == 2)
				return cast(string) sub.payload.idup;
			if (!haveItem && sub.number == userInputItem && sub.wireType == 2 && isTextItem(sub.payload))
			{
				itemText_ = cast(string) pbParse(sub.payload)[0].payload.idup;
				haveItem = true;
			}
		}
		if (haveItem)
			return itemText_;
	}
	throw new AgyStoreException("user message payload has no text");
}

/// Rewrite the text of a user_input step payload: the raw text (19.2) when
/// present and the first text-only item (19.3); further text-only items
/// belonged to the replaced text and are dropped, other items and fields are
/// kept byte for byte. A payload with neither is refused.
private ubyte[] patchUserInputText(const(ubyte)[] payload, string newText)
{
	auto text = cast(const(ubyte)[]) newText;
	ubyte[] rebuilt;
	size_t messages;
	foreach (ref f; pbParse(payload))
	{
		if (f.number == 1 && f.wireType == 0 && cast(long) f.varint != userInputStepType)
			throw new AgyStoreException(format!"payload is a step of type %d, not a user message"(f.varint));
		if (f.number != userInputField)
		{
			rebuilt ~= f.raw;
			continue;
		}
		if (f.wireType != 2 || ++messages > 1)
			throw new AgyStoreException("unexpected user message encoding");

		ubyte[] message;
		bool wroteRaw, wroteItem;
		foreach (ref sub; pbParse(f.payload))
		{
			if (sub.number == userInputRawText)
			{
				if (sub.wireType != 2 || wroteRaw)
					throw new AgyStoreException("unexpected user message text encoding");
				pbAppendBytes(message, userInputRawText, text);
				wroteRaw = true;
			}
			else if (sub.number == userInputItem && sub.wireType == 2 && isTextItem(sub.payload))
			{
				if (!wroteItem)
				{
					ubyte[] item;
					pbAppendBytes(item, itemText, text);
					pbAppendBytes(message, userInputItem, item);
					wroteItem = true;
				}
			}
			else
				message ~= sub.raw;
		}
		if (!wroteRaw && !wroteItem)
			throw new AgyStoreException("user message payload has no text");
		pbAppendBytes(rebuilt, userInputField, message);
	}
	if (messages != 1)
		throw new AgyStoreException("payload holds no user message");
	return rebuilt;
}

private bool isTextItem(const(ubyte)[] item)
{
	auto fields = pbParse(item);
	return fields.length == 1 && fields[0].number == itemText && fields[0].wireType == 2;
}

unittest
{
	// user_input payload shaped like agy 1.4.11's: type, a status field,
	// 19 {2: raw text, 3: {1: text}, 3: {7: mention}, 4: ""}
	ubyte[] textItem, mention, message, payload;
	pbAppendBytes(textItem, itemText, cast(const(ubyte)[]) "old text");
	pbAppendBytes(mention, 7, cast(const(ubyte)[]) "file:///x");
	pbAppendBytes(message, userInputRawText, cast(const(ubyte)[]) "old text");
	pbAppendBytes(message, userInputItem, textItem);
	pbAppendBytes(message, userInputItem, mention);
	pbAppendBytes(message, 4, null);
	pbAppendVarint(payload, (1 << 3) | 0);
	pbAppendVarint(payload, userInputStepType);
	pbAppendVarint(payload, (4 << 3) | 0);
	pbAppendVarint(payload, 3);
	pbAppendBytes(payload, userInputField, message);

	auto patched = patchUserInputText(payload, "new text");
	assert(userInputText(patched) == "new text");
	auto fields = pbParse(patched);
	assert(fields.length == 3 && fields[0].raw == pbParse(payload)[0].raw);
	auto subs = pbParse(fields[2].payload);
	assert(subs.length == 4);
	assert(isTextItem(subs[1].payload) && pbParse(subs[1].payload)[0].payload == cast(const(ubyte)[]) "new text");
	assert(subs[2].raw == pbParse(message)[2].raw); // mention kept
	assert(patchUserInputText(patched, "old text") == payload);

	// item-only shape (no raw text), as cydo-sent messages are stored
	ubyte[] itemOnlyMessage, itemOnly;
	pbAppendBytes(itemOnlyMessage, userInputItem, textItem);
	pbAppendBytes(itemOnlyMessage, userInputItem, mention);
	pbAppendVarint(itemOnly, (1 << 3) | 0);
	pbAppendVarint(itemOnly, userInputStepType);
	pbAppendBytes(itemOnly, userInputField, itemOnlyMessage);
	assert(userInputText(itemOnly) == "old text");
	auto patchedItemOnly = patchUserInputText(itemOnly, "new text");
	assert(userInputText(patchedItemOnly) == "new text");
	auto itemOnlySubs = pbParse(pbParse(patchedItemOnly)[1].payload);
	assert(itemOnlySubs.length == 2 && itemOnlySubs[0].number == userInputItem);
	assert(itemOnlySubs[1].raw == pbParse(itemOnlyMessage)[1].raw); // mention kept

	// not a user message
	ubyte[] other;
	pbAppendVarint(other, (1 << 3) | 0);
	pbAppendVarint(other, 15);
	bool threw;
	try
		patchUserInputText(other, "x");
	catch (AgyStoreException)
		threw = true;
	assert(threw);
}

unittest
{
	ubyte[] packed, gen, exec;
	foreach (v; [4, 5, 130])
		pbAppendVarint(packed, v);
	pbAppendBytes(gen, 2, packed);
	pbAppendBytes(gen, 4, cast(const(ubyte)[]) "0bfb03cc-ed8e-4e9e-9dc4-2d72f5760e37");
	assert(genMetadataMaxStep(gen) == 130);
	assert(genMetadataMaxStep(null) == -1);

	pbAppendVarint(exec, (1 << 3) | 0);
	pbAppendVarint(exec, 4);
	pbAppendVarint(exec, (3 << 3) | 0);
	pbAppendVarint(exec, 6);
	assert(executorMetadataStep(exec) == 6);

	bool threw;
	try
		genMetadataMaxStep([0x12, 0x05, 0x01]);
	catch (AgyStoreException)
		threw = true;
	assert(threw);
}

unittest
{
	import std.algorithm : canFind;
	import std.array : replace;
	import std.string : indexOf;

	auto transcript = `{"step_index":0,"type":"USER_INPUT","content":"a"}` ~ "\n"
		~ `{"step_index":1,"type":"PLANNER_RESPONSE","content":"b"}` ~ "\n"
		~ `{"step_index":2,"type":"USER_INPUT","content":"c"}` ~ "\n";
	assert(transcriptMaxStep(transcript) == 2);
	assert(transcriptMaxStep("") == -1);
	assert(transcriptPrefix(transcript, 1) == transcript[0 .. transcript.indexOf(`{"step_index":2`)]);
	assert(transcriptPrefix(transcript, -1) == "");
	auto edited = editTranscriptStep(transcript, 2, (string line) => line.replace(`"c"`, `"d"`));
	assert(edited !is null && transcriptMaxStep(edited) == 2 && edited.canFind(`"d"`) && !edited.canFind(`"c"`));
	assert(editTranscriptStep(transcript, 7, (string line) => line) is null);

	requireConversationId("0bfb03cc-ed8e-4e9e-9dc4-2d72f5760e37");
	bool threw;
	try
		requireConversationId("../../etc/passwd");
	catch (AgyStoreException)
		threw = true;
	assert(threw);
}

unittest
{
	import cydo.foundation.testing : TestDir;

	auto scratch = TestDir("agy-store-model");
	auto root = scratch.path;
	auto cid = "0bfb03cc-ed8e-4e9e-9dc4-2d72f5760e37";
	mkdirRecurse(buildPath(root, "conversations"));

	auto dbPath = agyStoreDbPath(root, cid);
	{
		auto db = Db.open(dbPath, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE);
		db.exec("CREATE TABLE gen_metadata (idx integer PRIMARY KEY, data blob, size integer NOT NULL DEFAULT 0);");
		db.exec("CREATE TABLE executor_metadata (idx integer PRIMARY KEY, data blob);");

		ubyte[] cfg0, gen0, execSub0, execOuter0, exec0;
		pbAppendBytes(cfg0, 28, cast(const(ubyte)[]) "claude-opus-5-5-high");
		pbAppendVarint(gen0, (2 << 3) | 0);
		pbAppendVarint(gen0, 1);
		pbAppendBytes(gen0, 3, cfg0);

		pbAppendBytes(execSub0, 28, cast(const(ubyte)[]) "claude-opus-5-5-high");
		pbAppendBytes(execOuter0, 1, execSub0);
		pbAppendVarint(exec0, (3 << 3) | 0);
		pbAppendVarint(exec0, 1);
		pbAppendBytes(exec0, 10, execOuter0);

		auto insGen = db.prepare("INSERT INTO gen_metadata (idx, data) VALUES (?, ?);");
		insGen.bindLong(1, 0);
		insGen.bindBlob(2, gen0);
		insGen.run();

		auto insExec = db.prepare("INSERT INTO executor_metadata (idx, data) VALUES (?, ?);");
		insExec.bindLong(1, 0);
		insExec.bindBlob(2, exec0);
		insExec.run();

		ubyte[] packed, cfg1, gen1;
		pbAppendVarint(packed, 3);
		pbAppendVarint(packed, 4);
		pbAppendBytes(cfg1, 28, cast(const(ubyte)[]) "gemini-4-argon-medium");
		pbAppendBytes(gen1, 2, packed);
		pbAppendBytes(gen1, 3, cfg1);

		insGen.reset();
		insGen.bindLong(1, 1);
		insGen.bindBlob(2, gen1);
		insGen.run();
	}

	int lastStep;
	assert(readAgyStoreLastModel(root, cid, lastStep) == "gemini-4-argon-medium");
	assert(lastStep == 4);
	auto stepModels = readAgyStoreStepModels(root, cid);
	assert(stepModels[1] == "claude-opus-5-5-high");
	assert(stepModels[3] == "gemini-4-argon-medium");
	assert(stepModels[4] == "gemini-4-argon-medium");
}

unittest
{
	import cydo.foundation.testing : TestDir;

	auto scratch = TestDir("agy-store-cut");
	auto root = scratch.path;

	ubyte[] genRow(const(int)[] steps)
	{
		ubyte[] packed, row;
		foreach (step; steps)
			pbAppendVarint(packed, step);
		if (steps.length > 0)
			pbAppendBytes(row, 2, packed);
		pbAppendBytes(row, 4, cast(const(ubyte)[]) "x");
		return row;
	}

	auto db = Db.open(buildPath(root, "store.db"), SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE);
	db.exec("CREATE TABLE gen_metadata (idx integer PRIMARY KEY, data blob, size integer NOT NULL DEFAULT 0);");
	auto ins = db.prepare("INSERT INTO gen_metadata (idx, data, size) VALUES (?1, ?2, length(?2));");
	foreach (i, steps; [[0, 1], [], [2, 3, 4], []])
	{
		ins.reset();
		ins.bindLong(1, i);
		ins.bindBlob(2, genRow(steps));
		ins.run();
	}

	cutGenMetadataAfter(db, 3);

	long[] idxs;
	int[][] stepLists;
	auto sel = db.prepare("SELECT idx, data, size FROM gen_metadata ORDER BY idx;");
	while (sel.step())
	{
		idxs ~= sel.columnLong(0);
		stepLists ~= genMetadataSteps(sel.columnBlob(1));
		assert(sel.columnLong(2) == sel.columnBlob(1).length);
	}
	// the mid-conversation empty row stays, the straddling row is trimmed,
	// and the trailing empty row (a generation after step 4) goes
	assert(idxs == [0L, 1, 2]);
	assert(stepLists == [[0, 1], [], [2, 3]]);

	auto blob = cast(ubyte[]) null;
	pbAppendBytes(blob, 3, cast(const(ubyte)[]) "9dc94e74-72f2-4d7b-aad4-f920daa809ec");
	pbAppendBytes(blob, 6, cast(const(ubyte)[]) "748e2dba-263c-49b8-9b50-b146eeb13984");
	auto moved = withConversationIdReplaced(blob, "748e2dba-263c-49b8-9b50-b146eeb13984",
		"0bfb03cc-ed8e-4e9e-9dc4-2d72f5760e37");
	auto movedFields = pbParse(moved);
	assert(movedFields[0].raw == pbParse(blob)[0].raw);
	assert(movedFields[1].payload == cast(const(ubyte)[]) "0bfb03cc-ed8e-4e9e-9dc4-2d72f5760e37");
}
