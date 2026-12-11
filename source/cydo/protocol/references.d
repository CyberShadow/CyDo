module cydo.protocol.references;

import ae.utils.json : JSONFragment, JSONPartial, jsonParse;
import cydo.protocol : Base;
import cydo.protocol.context_order : ContextTarget;
import std.algorithm : canFind, startsWith;
import std.container.rbtree : RedBlackTree;
import std.exception : enforce;
import std.typecons : Nullable, nullable;

@JSONPartial private struct NoticeProbe
{
    string uuid, type;
}

enum EventKind : ubyte
{
    other, userStart, assistantStart, turnStop, turnResult, sessionInit, sessionMetadata
}

enum EventFlag : ubyte
{
    nested = 1 << 0,
    meta = 1 << 1,
    synthetic = 1 << 2,
    sidechain = 1 << 3,
    pending = 1 << 4,
}

struct EventFacts
{
    EventKind kind;
    ubyte flags;

    bool isConversationUser() const
    {
        return kind == EventKind.userStart && flags == 0;
    }
}

static assert(EventFacts.sizeof == 2);

@JSONPartial private struct Probe
{
    string type, item_type, item_id, tool_use_id, task_id, run_id;
    Nullable!string parent_tool_use_id;
    string uuid, native_uuid, native_submission_uuid, browser_nonce, correlation_id;
    string consumed_as, agent, setup_anchor;
    ContextTarget owner;
    NoticeProbe notice;
    bool pending, is_replay, is_sidechain, is_meta, is_synthetic, native_uuid_ambiguous;

    string parentScope() const pure
    {
        if (parent_tool_use_id.isNull) return null;
        auto parent = parent_tool_use_id.get;
        return parent.length ? parent : null;
    }
    string[] merged_uuids;
}

@JSONPartial private struct Envelope
{
    Probe event;
    JSONFragment unconfirmedUserEvent;
    string browser_nonce, native_uuid, correlation_id;
}

private EventFacts eventFacts(ref const Probe event) pure
{
    EventKind kind;
    switch (event.type)
    {
    case "item/started":
        kind = event.item_type == "user_message" ? EventKind.userStart : EventKind.assistantStart;
        break;
    case "turn/stop": kind = EventKind.turnStop; break;
    case "turn/result": kind = EventKind.turnResult; break;
    case "session/init": kind = EventKind.sessionInit; break;
    case "session/metadata": kind = EventKind.sessionMetadata; break;
    default: break;
    }
    return EventFacts(kind, cast(ubyte)(
        (event.parentScope.length ? EventFlag.nested : 0)
        | (event.is_meta ? EventFlag.meta : 0)
        | (event.is_synthetic ? EventFlag.synthetic : 0)
        | (event.is_sidechain ? EventFlag.sidechain : 0)
        | (event.pending ? EventFlag.pending : 0)));
}

package(cydo) struct PersistedUserIdentities
{
    string primary;
    string[] merged;
}

// A hash lookup selects the bucket. Ordered selection and strict deletion
// touch only the tree path, even when many rows share an identity.
private struct OrderedBuckets(Key, Entry, alias less = "a < b")
{
    alias Tree = RedBlackTree!(Entry, less);
    private Tree[Key] buckets;

    void put(Key key, Entry entry)
    {
        if (auto bucket = key in buckets)
        {
            bucket.removeKey(entry);
            bucket.insert(entry);
        }
        else
            buckets[key] = new Tree(entry);
    }

    void remove(Key key, Entry entry)
    {
        auto bucket = buckets[key];
        auto removed = bucket.removeKey(entry);
        assert(removed == 1);
        if (bucket.empty) buckets.remove(key);
    }

    Nullable!Entry first(Key key)
    {
        if (auto bucket = key in buckets) return nullable(bucket.front);
        return Nullable!Entry.init;
    }

    Nullable!Entry firstExcept(Key key, scope bool delegate(Entry) excluded)
    {
        if (auto bucket = key in buckets)
        {
            auto entries = (*bucket)[];
            if (excluded(entries.front)) entries.popFront();
            if (!entries.empty) return nullable(entries.front);
        }
        return Nullable!Entry.init;
    }

    Nullable!Entry last(Key key)
    {
        if (auto bucket = key in buckets) return nullable(bucket.back);
        return Nullable!Entry.init;
    }
}

/// No map stores an origin that a later event can change. User rows are
/// referenced by entity id and stamped with their current origin. Item and
/// run origins are immutable for the entity's lifetime.
struct ReferenceIndex
{
    private alias absent = Base.absent;
    private alias missing = Base.missing;

    // Rows append at their creation sequence, except user echoes inserted
    // immediately before a streaming row. Echoes there retain insertion order.
    private struct DisplayOrder
    {
        size_t position;
        size_t insertion = size_t.max;

        bool before(DisplayOrder other) const
        {
            return position < other.position ||
                (position == other.position && insertion < other.insertion);
        }
    }

    private struct Positioned
    {
        DisplayOrder order;
        size_t value;
    }

    private alias byDisplayOrder = (Positioned a, Positioned b) => a.order.before(b.order);

    private struct Item
    {
        size_t seq, row;
        bool tool;
    }

    private struct AssistantRow
    {
        Item[string] blocks;
        size_t embeddedBlocks;
        bool[string] contextIds;
        string scopeId;
        bool streaming = true;
    }

    private Item[string] items;
    private size_t[string] streams;
    private AssistantRow[size_t] assistantRows;
    private OrderedBuckets!(string, Positioned, byDisplayOrder) messages;

    private void closeStream(string scopeId)
    {
        if (auto row = scopeId in streams)
        {
            assistantRows[*row].streaming = false;
            streams.remove(scopeId);
        }
    }

    private void addMessageIdentity(string id, DisplayOrder order, size_t seq)
    {
        if (id.length) messages.put(id, Positioned(order, seq));
    }

    private void removeMessageIdentity(string id, DisplayOrder order)
    {
        if (!id.length) return;
        messages.remove(id, Positioned(order));
    }

    private int messageOrigin(string id)
    {
        auto last = messages.last(id);
        return last.isNull ? missing : cast(int) last.get.value;
    }

    private int toolOrigin(string id)
    {
        if (auto item = id in items)
            if (item.tool) return cast(int) item.seq;
        return missing;
    }

    private struct RunKey
    {
        string task, run;
    }

    private size_t[RunKey] standaloneRuns;
    private RunKey[size_t] toolRuns;
    private OrderedBuckets!(RunKey, size_t) toolOwners;

    private void removeRun(size_t owner)
    {
        if (auto key = owner in toolRuns)
        {
            toolOwners.remove(*key, owner);
            toolRuns.remove(owner);
        }
    }

    private enum UserKind { receipt, start, echo }

    private struct User
    {
        size_t id, seq;
        UserKind kind;
        DisplayOrder order;
        string uuid, nativeSubmission, nonce, correlation, parent, expectedNative;
        bool pending, provisional, sidechain, echoPending, hasParent;
        // Merge membership uses the creating event's native UUID even after steering.
        string wireNativeSubmission;

        bool mergeEligible() const
        {
            return !parent.length && !sidechain;
        }

        Positioned position() const
        {
            return Positioned(order, id);
        }
    }

    private enum Identity { uuid, submission, nonce, correlation, expected, merge, canonical, unboundNonce }
    private enum Match { scoped, pending, global, receipt }

    private struct UserKey
    {
        Identity kind;
        Match match;
        string parent, value;
        bool sidechain;
    }

    private User[size_t] users;
    private struct MergeRef
    {
        size_t entity, mergeSeq;
    }

    private MergeRef[string] mergedUsers;
    private OrderedBuckets!(UserKey, Positioned, byDisplayOrder) identities;
    private bool[size_t] replayPending;
    private string configuredDriver;
    private string sessionDriver;

    this(string driver)
    {
        configuredDriver = driver;
    }

    package(cydo) void configureDriver(string driver)
    {
        configuredDriver = driver;
    }

    package(cydo) void reset()
    {
        this = ReferenceIndex(configuredDriver);
    }

    private UserKey[] userKeys(ref const User user)
    {
        UserKey[] keys;
        void add(Identity kind, Match match, string value, string parent = null, bool sidechain = false)
        {
            if (!value.length) return;
            auto key = UserKey(kind, match, parent, value, sidechain);
            if (!keys.canFind(key)) keys ~= key;
        }

        void echoKeys(Match match)
        {
            add(Identity.uuid, match, user.uuid, user.parent, user.sidechain);
            add(Identity.submission, match, user.nativeSubmission, user.parent, user.sidechain);
            add(Identity.nonce, match, user.nonce, user.parent, user.sidechain);
            add(Identity.correlation, match, user.correlation, user.parent, user.sidechain);
            add(Identity.expected, match, user.expectedNative, user.parent, user.sidechain);
            if (!user.nativeSubmission.length && !user.expectedNative.length)
                add(Identity.unboundNonce, match, user.nonce, user.parent, user.sidechain);
        }

        echoKeys(Match.scoped);
        if (user.pending || user.provisional) echoKeys(Match.pending);
        add(Identity.uuid, Match.global, user.uuid);
        add(Identity.nonce, Match.global, user.nonce);
        if (!user.hasParent && !user.sidechain)
        {
            add(Identity.nonce, Match.receipt, user.nonce);
            add(Identity.uuid, Match.receipt, user.uuid);
            add(Identity.submission, Match.receipt, user.nativeSubmission);
            add(Identity.correlation, Match.receipt, user.correlation);
        }
        if (user.mergeEligible)
        {
            if (user.kind == UserKind.echo)
                add(Identity.canonical, Match.global, user.uuid);
            add(Identity.merge, Match.global, user.uuid);
            add(Identity.merge, Match.global, user.wireNativeSubmission);
            add(Identity.merge, Match.global, user.nonce);
        }
        return keys;
    }

    private void addUser(User user)
    {
        user.id = user.seq;
        foreach (key; userKeys(user)) identities.put(key, user.position);
        users[user.id] = user;
        addMessageIdentity(user.uuid, user.order, user.seq);
        if (user.echoPending) replayPending[user.id] = true;
    }

    private void removeUser(size_t id)
    {
        auto row = id in users;
        foreach (key; userKeys(*row)) identities.remove(key, row.position);
        removeMessageIdentity(row.uuid, row.order);
        users.remove(id);
        replayPending.remove(id);
    }

    private void updateUser(ref User row, User next)
    {
        assert(row.id == next.id);
        auto oldKeys = userKeys(row);
        auto newKeys = userKeys(next);
        auto moved = row.order != next.order;
        foreach (key; oldKeys)
            if (moved || !newKeys.canFind(key)) identities.remove(key, row.position);
        foreach (key; newKeys)
            if (moved || !oldKeys.canFind(key)) identities.put(key, next.position);

        if (row.uuid != next.uuid || moved || row.seq != next.seq)
        {
            removeMessageIdentity(row.uuid, row.order);
            addMessageIdentity(next.uuid, next.order, next.seq);
        }
        if (row.echoPending != next.echoPending)
        {
            if (next.echoPending) replayPending[row.id] = true;
            else replayPending.remove(row.id);
        }
        row = next;
    }

    private int firstUser(Identity kind, Match match, string value, string parent = null, bool sidechain = false)
    {
        auto first = identities.first(UserKey(kind, match, parent, value, sidechain));
        return first.isNull ? missing : cast(int) first.get.value;
    }

    private int firstMergeUser(string value, size_t excluding = size_t.max)
    {
        if (!value.length) return missing;
        auto first = identities.firstExcept(UserKey(Identity.merge, Match.global, null, value),
            (entry) => entry.value == excluding);
        return first.isNull ? missing : cast(int) first.get.value;
    }

    private void findFirst(ref int best, Identity kind, Match match, string value, string parent = null, bool sidechain = false)
    {
        auto candidate = firstUser(kind, match, value, parent, sidechain);
        if (candidate != missing && (best == missing || users[candidate].order.before(users[best].order)))
            best = candidate;
    }

    private void promoteReplayUsers()
    {
        // Every visited row changes state and leaves this set.
        auto pending = replayPending;
        replayPending = null;
        foreach (id, _; pending)
        {
            auto row = users[id];
            row.echoPending = row.pending = false;
            updateUser(users[id], row);
        }
    }

    private Base commitReceipt(size_t seq, Envelope receipt)
    {
        if (!receipt.browser_nonce.length && !receipt.native_uuid.length)
            return Base.init;

        int previous = missing;
        findFirst(previous, Identity.nonce, Match.receipt, receipt.browser_nonce);
        findFirst(previous, Identity.uuid, Match.receipt, receipt.native_uuid);
        findFirst(previous, Identity.submission, Match.receipt, receipt.native_uuid);
        findFirst(previous, Identity.correlation, Match.receipt, receipt.correlation_id);
        if (previous != missing)
            return Base(cast(int) users[previous].seq);

        addUser(User(seq: seq, kind: UserKind.receipt, order: DisplayOrder(seq), nativeSubmission: receipt.native_uuid,
            nonce: receipt.browser_nonce, correlation: receipt.correlation_id,
            wireNativeSubmission: receipt.native_uuid,
            pending: true, provisional: true));
        return Base(missing);
    }

    private int matchingEcho(Probe e, string parent, bool sidechain)
    {
        auto match = e.native_submission_uuid.length ? Match.scoped : Match.pending;
        int previous = missing;
        findFirst(previous, Identity.uuid, match, e.native_submission_uuid, parent, sidechain);
        findFirst(previous, Identity.nonce, match, e.browser_nonce, parent, sidechain);
        findFirst(previous, Identity.expected, match, e.uuid, parent, sidechain);
        findFirst(previous, Identity.submission, match, e.uuid, parent, sidechain);
        auto driver = sessionDriver.length ? sessionDriver : configuredDriver;
        if (driver == "codex")
            findFirst(previous, Identity.correlation, match, e.correlation_id, parent, sidechain);
        if (driver == "claude" && !e.native_uuid_ambiguous)
            findFirst(previous, Identity.unboundNonce, match, e.uuid, parent, sidechain);

        return previous;
    }

    private Base commitUser(size_t seq, Probe e)
    {
        const dependent = !e.pending && !e.uuid.startsWith("enqueue-");

        auto parent = e.parentScope;
        auto order = DisplayOrder(seq);
        if (!e.is_meta)
            if (auto row = parent in streams)
                order = DisplayOrder(*row, seq);
        User echo = User(seq: seq, kind: dependent ? UserKind.echo : UserKind.start, order: order, uuid: e.uuid, nativeSubmission: e.native_submission_uuid,
            nonce: e.browser_nonce, correlation: e.correlation_id,
            wireNativeSubmission: e.native_submission_uuid,
            parent: parent, pending: e.pending, sidechain: e.is_sidechain,
            hasParent: !e.parent_tool_use_id.isNull);

        if (!dependent)
        {
            addUser(echo);
            return Base.init;
        }

        if (echo.mergeEligible())
        {
            MergeRef* latest;
            foreach (identity; [echo.uuid, echo.wireNativeSubmission, echo.nonce])
                if (identity.length)
                    if (auto candidate = identity in mergedUsers)
                        if (latest is null || candidate.mergeSeq > latest.mergeSeq)
                            latest = candidate;
            if (latest !is null)
            {
                auto row = latest.entity in users;
                auto mergeSeq = cast(int) latest.mergeSeq;
                if (row is null) return Base(missing, absent, absent, mergeSeq);
                assert(row.kind == UserKind.echo && row.mergeEligible());
                return Base(cast(int) row.seq, absent, absent, mergeSeq);
            }
        }

        enforce(!e.is_sidechain || matchingEcho(e, null, false) == missing,
            "Sidechain echo claims a root submission");
        auto previous = matchingEcho(e, parent, e.is_sidechain);

        if (previous != missing)
        {
            auto row = users[previous];
            echo.echoPending = e.is_replay && row.pending;
            echo.pending = echo.echoPending;
            echo.id = row.id;
            updateUser(users[previous], echo);
            return Base(cast(int) row.seq);
        }
        addUser(echo);
        return Base(missing);
    }

    struct CommitResult
    {
        Base base;
        EventFacts facts;
    }

    static EventFacts classify(scope const(char)[] raw)
    {
        if (raw.length == 0 || raw[0] != '{') return EventFacts.init;
        auto envelope = jsonParse!Envelope(raw);
        return eventFacts(envelope.event);
    }

    CommitResult commit(size_t seq, scope const(char)[] raw, bool indexRawUser = false,
        scope PersistedUserIdentities* identities = null)
    {
        // HistoryStore also accepts opaque entries in its unit fixtures.
        if (raw.length == 0 || raw[0] != '{') return CommitResult.init;
        auto envelope = jsonParse!Envelope(raw);
        return CommitResult(commitEnvelope(seq, envelope, indexRawUser, identities),
            eventFacts(envelope.event));
    }

    private Base commitEnvelope(size_t seq, Envelope envelope, bool indexRawUser,
        scope PersistedUserIdentities* identities)
    {
        auto event = envelope.event;
        // Canonical events take precedence for identity lookup, even when a
        // receipt is also present. Display references keep their own precedence.
        if (identities !is null)
            switch (event.type)
            {
            case "item/started":
                if (indexRawUser && event.item_type == "user_message")
                    identities.primary = event.uuid;
                break;
            case "user_message/merged":
                *identities = PersistedUserIdentities(event.uuid, event.merged_uuids);
                break;
            case "user_message/consumed":
                if (event.consumed_as == "steering")
                    identities.primary = event.native_uuid;
                break;
            default:
                break;
            }
        if (envelope.unconfirmedUserEvent.json.length)
            return commitReceipt(seq, envelope);
        if (event.type == "agent/context")
        {
            auto owner = event.owner.kind == "tool"
                ? toolOrigin(event.owner.id)
                : messageOrigin(event.owner.id);
            auto anchor = event.setup_anchor.length
                ? messageOrigin(event.setup_anchor) : absent;
            return Base(owner, anchor);
        }
        if (event.type == "task/notification")
        {
            auto key = RunKey(event.task_id, event.run_id);
            auto start = key in standaloneRuns;
            auto launcher = toolOwners.first(key);
            return Base(start is null ? missing : cast(int) *start, absent,
                launcher.isNull ? missing : cast(int) launcher.get);
        }
        if (event.type == "item/started" && event.item_type == "user_message")
            return commitUser(seq, event);
        return Base(commitEvent(seq, event));
    }

    private void commitNotice(size_t seq, string uuid)
    {
        if (auto root = null in streams)
        {
            auto row = *root;
            assistantRows[row].embeddedBlocks++;
            if (uuid.length)
            {
                addMessageIdentity(uuid, DisplayOrder(row), seq);
                assistantRows[row].contextIds[uuid] = true;
            }
        }
        else
            addMessageIdentity(uuid, DisplayOrder(seq), seq);
    }

    private int commitEvent(size_t seq, Probe e)
    {
        auto key = RunKey(e.task_id, e.run_id);
        auto parent = e.parentScope;
        switch (e.type)
        {
            case "session/init":
                if (e.agent.length) sessionDriver = e.agent;
                return absent;
            case "turn/stop":
                if (auto row = parent in streams)
                {
                    if (e.uuid.length)
                    {
                        // The stop names a row that was created by its opener.
                        // Revisit nested row cuts when virtual subagents
                        // (cydo/54822) can each have their own task stream.
                        addMessageIdentity(e.uuid, DisplayOrder(*row), *row);
                        assistantRows[*row].contextIds[e.uuid] = true;
                    }
                    closeStream(parent);
                }
                return absent;
            case "turn/result":
                closeStream(null);
                return absent;
            case "agent/command_output":
            case "session/compacted":
                addMessageIdentity(e.uuid, DisplayOrder(seq), seq);
                return absent;
            case "agent/notice":
                commitNotice(seq, e.uuid);
                return absent;
            case "turn/retracted":
                commitNotice(seq, e.notice.type == "agent/notice" ? e.notice.uuid : null);
                return absent;
            case "agent/unrecognized":
            case "cydo/task_diagnostic":
                commitNotice(seq, null);
                return absent;
            case "item/started":
                if (!parent.length && !e.is_sidechain &&
                    (e.item_type == "text" || e.item_type == "thinking" || e.item_type == "tool_use"))
                    promoteReplayUsers();
                auto stream = parent in streams;
                auto row = stream ? *stream : (streams[parent] = seq);
                if (!stream) assistantRows[row] = AssistantRow(scopeId: parent);
                auto blocks = &assistantRows[row].blocks;
                auto prior = e.item_id in *blocks;
                items[e.item_id] = prior ? *prior
                    : ((*blocks)[e.item_id] = Item(seq, row, e.item_type == "tool_use"));
                return absent;
            case "item/abandoned":
                if (auto current = e.item_id in items)
                {
                    auto item = *current;
                    auto row = item.row in assistantRows;
                    enforce(!row.scopeId.length, "Nested item abandonment for " ~ e.item_id);
                    row.blocks.remove(e.item_id);
                    removeRun(item.seq);
                    items.remove(e.item_id);
                    if (!row.blocks.length && !row.embeddedBlocks)
                    {
                        if (row.streaming) streams.remove(row.scopeId);
                        foreach (id, _; row.contextIds) removeMessageIdentity(id, DisplayOrder(item.row));
                        assistantRows.remove(item.row);
                    }
                    return cast(int) item.seq;
                }
                return missing;
            case "item/delta":
            case "item/completed":
            case "item/result":
            case "item/denied":
            case "item/permission":
                if (auto item = e.item_id in items) return cast(int) item.seq;
                return missing;
            case "cydo/item_enriched":
                return toolOrigin(e.item_id);
            case "task/started":
                auto launcher = toolOrigin(e.tool_use_id);
                if (launcher != missing)
                {
                    removeRun(launcher);
                    toolRuns[launcher] = key;
                    toolOwners.put(key, launcher);
                    return launcher;
                }
                if (key !in standaloneRuns) standaloneRuns[key] = seq;
                return missing;
            case "task/updated":
                auto owner = toolOwners.first(key);
                if (!owner.isNull) return cast(int) owner.get;
                if (auto start = key in standaloneRuns) return cast(int) *start;
                return missing;
            case "user_message/consumed":
                int id = missing;
                findFirst(id, Identity.uuid, Match.global, e.uuid);
                findFirst(id, Identity.nonce, Match.global, e.correlation_id);
                if (id == missing) return missing;
                auto row = users[id];
                auto base = cast(int) row.seq;
                if (e.consumed_as == "cancelled" ||
                    (e.consumed_as == "turn_start" && e.native_uuid.length &&
                     e.native_uuid != e.uuid && row.uuid.startsWith("enqueue-")))
                {
                    removeUser(id);
                    return base;
                }

                row.pending = row.echoPending = false;
                if (row.provisional)
                {
                    row.expectedNative = e.native_uuid;
                    row.provisional = e.native_uuid.length != 0;
                }
                if (e.consumed_as == "steering") row.nativeSubmission = e.native_uuid;
                updateUser(users[id], row);
                return base;
            case "user_message/merged":
                auto canonical = firstUser(Identity.canonical, Match.global, e.uuid);
                foreach (member; e.merged_uuids)
                {
                    if (canonical != missing)
                        mergedUsers[member] = MergeRef(users[canonical].id, seq);
                    for (auto id = firstMergeUser(member, canonical);
                        id != missing;
                        id = firstMergeUser(member, canonical))
                        removeUser(id);
                }

                return canonical == missing ? missing : cast(int) users[canonical].seq;
            default:
                return absent;
        }
    }
}

@("Replay facts classify event kinds independently of display references")
unittest
{
    static struct Case { string raw; EventKind kind; }
    Case[] cases = [
        Case(`{"event":{"type":"item/started","item_type":"user_message"}}`, EventKind.userStart),
        Case(`{"event":{"type":"item/started","item_type":"tool_use"}}`, EventKind.assistantStart),
        Case(`{"event":{"type":"item/started"}}`, EventKind.assistantStart),
        Case(`{"event":{"type":"turn/stop"}}`, EventKind.turnStop),
        Case(`{"event":{"type":"turn/result"}}`, EventKind.turnResult),
        Case(`{"event":{"type":"session/init"}}`, EventKind.sessionInit),
        Case(`{"event":{"type":"session/metadata"}}`, EventKind.sessionMetadata),
        Case(`{"event":{"type":"session/init"},"unconfirmedUserEvent":{}}`, EventKind.sessionInit),
        Case(`{"unconfirmedUserEvent":{"type":"session/init","pending":true}}`, EventKind.other),
        Case(`{"type":"session/init"}`, EventKind.other),
        Case("opaque", EventKind.other),
        Case(`{"event":{"type":"item/started","item_type":"text","text":"` ~ "\xFF" ~ `"}}`,
            EventKind.assistantStart),
    ];
    ReferenceIndex index;
    foreach (seq, test; cases)
    {
        const expected = EventFacts(test.kind, 0);
        const facts = ReferenceIndex.classify(test.raw);
        assert(facts == expected, test.raw);
        assert(index.commit(seq, test.raw).facts == expected, test.raw);
        assert(facts.isConversationUser == (test.kind == EventKind.userStart), test.raw);
    }
}

@("Replay facts retain each conversation user exclusion flag")
unittest
{
    static struct Case { string fields; ubyte flags; }
    Case[] cases = [
        Case(`"parent_tool_use_id":"tool"`, EventFlag.nested),
        Case(`"is_meta":true`, EventFlag.meta),
        Case(`"is_synthetic":true`, EventFlag.synthetic),
        Case(`"is_sidechain":true`, EventFlag.sidechain),
        Case(`"pending":true`, EventFlag.pending),
        Case(`"is_meta":true,"is_synthetic":true,"pending":true`,
            EventFlag.meta | EventFlag.synthetic | EventFlag.pending),
        Case(`"parent_tool_use_id":"","is_meta":false,"pending":false`, 0),
        Case(`"parent_tool_use_id":null`, 0),
    ];
    ReferenceIndex index;
    foreach (seq, test; cases)
    {
        auto raw = `{"event":{"type":"item/started","item_type":"user_message",` ~ test.fields ~ "}}";
        const expected = EventFacts(EventKind.userStart, test.flags);
        const facts = ReferenceIndex.classify(raw);
        assert(facts == expected, raw);
        assert(index.commit(seq, raw).facts == expected, raw);
        assert(facts.isConversationUser == (test.flags == 0), raw);
    }

    enum nested = `{"event":{"type":"item/started","item_type":"text","parent_tool_use_id":"tool"}}`;
    const expected = EventFacts(EventKind.assistantStart, EventFlag.nested);
    assert(ReferenceIndex.classify(nested) == expected);
    assert(index.commit(cases.length, nested).facts == expected);
}

@("Item references resolve to the original start until abandonment or a different row")
unittest
{
    ReferenceIndex index;
    size_t seq;
    auto commit(string event)
    {
        return index.commit(seq++, `{"event":` ~ event ~ "}").base.primary;
    }
    auto start = `{"type":"item/started","item_type":"tool_use","item_id":"tool"}`;
    auto mutation(string type)
    {
        return `{"type":"` ~ type ~ `","item_id":"tool"}`;
    }

    foreach (type; ["item/delta", "item/completed", "item/result", "item/denied",
        "item/permission", "cydo/item_enriched", "item/abandoned"])
        assert(commit(mutation(type)) == Base.missing);

    auto original = seq;
    assert(commit(start) == Base.absent);
    assert(commit(start) == Base.absent);
    foreach (type; ["item/delta", "item/completed", "item/result", "item/denied",
        "item/permission", "cydo/item_enriched"])
        assert(commit(mutation(type)) == original);

    assert(commit(`{"type":"turn/stop"}`) == Base.absent);
    auto nextRow = seq;
    assert(commit(start) == Base.absent);
    assert(commit(mutation("item/abandoned")) == nextRow);
    assert(commit(mutation("item/result")) == Base.missing);
    auto restarted = seq;
    assert(commit(start) == Base.absent);
    assert(commit(mutation("item/result")) == restarted);
}

@("Run references track standalone owners and launcher replacement")
unittest
{
    ReferenceIndex index;
    size_t seq;
    auto commit(string event)
    {
        return index.commit(seq++, `{"event":` ~ event ~ "}").base.primary;
    }
    auto notify(string run)
    {
        return index.commit(seq++, `{"event":{"type":"task/notification","task_id":"a","run_id":"`
            ~ run ~ `","tool_use_id":"launcher"}}`).base;
    }
    assert(notify("old") == Base(Base.missing, Base.absent, Base.missing));
    assert(commit(`{"type":"task/updated","task_id":"a","run_id":"old","status":"running"}`) == Base.missing);
    auto standalone = seq;
    assert(commit(`{"type":"task/started","task_id":"a","run_id":"old"}`) == Base.missing);
    assert(notify("old") == Base(cast(int) standalone, Base.absent, Base.missing));
    assert(commit(`{"type":"task/updated","task_id":"a","run_id":"old","status":"running"}`) == standalone);
    auto tool = seq;
    assert(commit(`{"type":"item/started","item_type":"tool_use","item_id":"launcher"}`) == Base.absent);
    assert(commit(`{"type":"task/started","task_id":"a","run_id":"old","tool_use_id":"launcher"}`) == tool);
    assert(notify("old") == Base(cast(int) standalone, Base.absent, cast(int) tool));
    assert(commit(`{"type":"task/started","task_id":"a","run_id":"new","tool_use_id":"launcher"}`) == tool);
    assert(notify("new") == Base(Base.missing, Base.absent, cast(int) tool));
    assert(notify("old") == Base(cast(int) standalone, Base.absent, Base.missing));
    assert(commit(`{"type":"task/updated","task_id":"a","run_id":"new","error":"failed"}`) == tool);
    assert(commit(`{"type":"task/updated","task_id":"a","run_id":"old","status":"running"}`) == standalone);
}

@("User row references follow receipts, echoes, queue removal and merges")
unittest
{
    ReferenceIndex index;
    assert(index.commit(0, `{"unconfirmedUserEvent":{},"browser_nonce":"client"}`).base == Base(Base.missing));
    assert(index.commit(1, `{"event":{"type":"item/started","item_type":"user_message","uuid":"echo","browser_nonce":"client"}}`).base == Base(0));
    assert(index.commit(2, `{"event":{"type":"user_message/consumed","uuid":"echo","consumed_as":"cancelled"}}`).base == Base(1));
    assert(index.commit(3, `{"event":{"type":"user_message/consumed","uuid":"echo"}}`).base == Base(Base.missing));
    assert(index.commit(4, `{"event":{"type":"item/started","item_type":"user_message","uuid":"enqueue-1","pending":true}}`).base == Base.init);
    assert(index.commit(5, `{"event":{"type":"user_message/consumed","uuid":"enqueue-1","consumed_as":"turn_start","native_uuid":"canon"}}`).base == Base(4));
    assert(index.commit(6, `{"event":{"type":"user_message/consumed","uuid":"enqueue-1"}}`).base == Base(Base.missing));
    assert(index.commit(7, `{"event":{"type":"item/started","item_type":"user_message","uuid":"canon"}}`).base == Base(Base.missing));
    assert(index.commit(8, `{"event":{"type":"user_message/merged","uuid":"missing","merged_uuids":["extra"]}}`).base == Base(Base.missing));
    assert(index.commit(9, `{"event":{"type":"user_message/merged","uuid":"canon","merged_uuids":["extra"]}}`).base == Base(7));
    assert(index.commit(10, `{"event":{"type":"item/started","item_type":"user_message","uuid":"extra"}}`).base == Base(7, Base.absent, Base.absent, 9));
    assert(index.commit(11, `{"event":{"type":"user_message/consumed","uuid":"extra"}}`).base == Base(Base.missing));
}

@("Pending replay starts do not replace a stored user row")
unittest
{
    ReferenceIndex index;
    index.commit(0, `{"unconfirmedUserEvent":{},"browser_nonce":"client"}`);
    assert(index.commit(1, `{"event":{"type":"item/started","item_type":"user_message","uuid":"pending","browser_nonce":"client","pending":true,"is_replay":true}}`).base == Base.init);
    assert(index.commit(2, `{"event":{"type":"user_message/consumed","correlation_id":"client"}}`).base == Base(0));
    assert(index.commit(3, `{"event":{"type":"user_message/consumed","uuid":"pending"}}`).base == Base(1));
}

@("Context references distinguish the owner, the setup anchor and an absent anchor")
unittest
{
    ReferenceIndex index;
    auto context = `{"event":{"type":"agent/context","owner":{"kind":"tool","id":"tool"},"setup_anchor":"user"}}`;
    assert(index.commit(0, context).base == Base(Base.missing, Base.missing));
    assert(index.commit(1, `{"event":{"type":"item/started","item_type":"user_message","uuid":"user"}}`).base == Base(Base.missing));
    assert(index.commit(2, `{"event":{"type":"item/started","item_type":"tool_use","item_id":"tool"}}`).base == Base.init);
    assert(index.commit(3, context).base == Base(2, 1));
    assert(index.commit(4, `{"event":{"type":"agent/context","owner":{"kind":"message","id":"user"}}}`).base == Base(1));
}

@("Interleaved item starts reuse the original block in each streaming row")
unittest
{
    ReferenceIndex index;
    index.commit(0, `{"event":{"type":"item/started","item_type":"tool_use","item_id":"shared"}}`);
    index.commit(1, `{"event":{"type":"item/started","item_type":"tool_use","item_id":"shared","parent_tool_use_id":"b"}}`);
    index.commit(2, `{"event":{"type":"item/started","item_type":"tool_use","item_id":"shared"}}`);
    assert(index.commit(3, `{"event":{"type":"item/delta","item_id":"shared"}}`).base == Base(0));
    assert(index.commit(4, `{"event":{"type":"item/abandoned","item_id":"shared"}}`).base == Base(0));
    index.commit(5, `{"event":{"type":"item/started","item_type":"tool_use","item_id":"shared","parent_tool_use_id":"b"}}`);
    assert(index.commit(6, `{"event":{"type":"item/delta","item_id":"shared"}}`).base == Base(1));
}

@("Consumption resolves nested users and cancellation removes context targets")
unittest
{
    ReferenceIndex index;
    index.commit(0, `{"event":{"type":"item/started","item_type":"user_message","uuid":"nested","parent_tool_use_id":"tool","pending":true}}`);
    assert(index.commit(1, `{"event":{"type":"user_message/consumed","uuid":"nested","consumed_as":"cancelled"}}`).base == Base(0));
    assert(index.commit(2, `{"event":{"type":"user_message/consumed","uuid":"nested"}}`).base == Base(Base.missing));

    index = ReferenceIndex.init;
    index.commit(0, `{"event":{"type":"item/started","item_type":"user_message","uuid":"pending","pending":true}}`);
    index.commit(1, `{"event":{"type":"user_message/consumed","uuid":"pending","consumed_as":"cancelled"}}`);
    assert(index.commit(2, `{"event":{"type":"agent/context","owner":{"kind":"message","id":"pending"},"setup_anchor":"pending"}}`).base
        == Base(Base.missing, Base.missing));
}

@("Submission lookups follow display order and re-originating removes the old context target")
unittest
{
    ReferenceIndex index;
    index.commit(0, `{"event":{"type":"item/started","item_type":"text","item_id":"reply"}}`);
    index.commit(1, `{"unconfirmedUserEvent":{},"browser_nonce":"shared"}`);
    index.commit(2, `{"event":{"type":"item/started","item_type":"user_message","uuid":"queued","browser_nonce":"shared","pending":true}}`);
    assert(index.commit(3, `{"event":{"type":"item/started","item_type":"user_message","uuid":"echo","browser_nonce":"shared"}}`).base == Base(2));
    assert(index.commit(4, `{"event":{"type":"agent/context","owner":{"kind":"message","id":"echo"},"setup_anchor":"queued"}}`).base
        == Base(3, Base.missing));
    assert(index.commit(5, `{"event":{"type":"user_message/consumed","correlation_id":"shared","consumed_as":"cancelled"}}`).base == Base(3));
    assert(index.commit(6, `{"event":{"type":"user_message/consumed","correlation_id":"shared","consumed_as":"cancelled"}}`).base == Base(1));
}

@("Merge requires a confirmed canonical echo and removes every matching member")
unittest
{
    ReferenceIndex index;
    index.commit(0, `{"event":{"type":"item/started","item_type":"text","item_id":"reply"}}`);
    index.commit(1, `{"unconfirmedUserEvent":{},"browser_nonce":"canonical"}`);
    index.commit(2, `{"event":{"type":"item/started","item_type":"user_message","uuid":"canonical","pending":true}}`);
    index.commit(3, `{"event":{"type":"item/started","item_type":"user_message","uuid":"one","browser_nonce":"member","pending":true}}`);
    index.commit(4, `{"event":{"type":"item/started","item_type":"user_message","uuid":"two","browser_nonce":"member","pending":true}}`);
    assert(index.commit(5, `{"event":{"type":"user_message/merged","uuid":"canonical","merged_uuids":["member","canonical"]}}`).base == Base(Base.missing));
    assert(index.commit(6, `{"event":{"type":"user_message/consumed","uuid":"canonical","correlation_id":"canonical"}}`).base == Base(Base.missing));
    assert(index.commit(7, `{"event":{"type":"agent/context","owner":{"kind":"message","id":"one"},"setup_anchor":"two"}}`).base
        == Base(Base.missing, Base.missing));
}

@("Root results leave nested rows open and only existing rows acquire context identities")
unittest
{
    ReferenceIndex index;
    index.commit(0, `{"event":{"type":"item/started","item_type":"tool_use","item_id":"nested","parent_tool_use_id":"tool"}}`);
    index.commit(1, `{"event":{"type":"turn/result","parent_tool_use_id":"tool"}}`);
    index.commit(2, `{"event":{"type":"item/started","item_type":"tool_use","item_id":"nested","parent_tool_use_id":"tool"}}`);
    assert(index.commit(3, `{"event":{"type":"item/delta","item_id":"nested"}}`).base == Base(0));
    index.commit(4, `{"event":{"type":"turn/stop","uuid":"orphan"}}`);
    index.commit(5, `{"event":{"type":"turn/stop","uuid":"closed","parent_tool_use_id":"tool"}}`);
    assert(index.commit(6, `{"event":{"type":"agent/context","owner":{"kind":"message","id":"closed"},"setup_anchor":"orphan"}}`).base
        == Base(0, Base.missing));
    import std.exception : assertThrown;
    assertThrown(index.commit(7, `{"event":{"type":"item/abandoned","item_id":"nested"}}`).base);
    assert(index.commit(8, `{"event":{"type":"agent/context","owner":{"kind":"message","id":"closed"}}}`).base
        == Base(0));
}

@("Context selects the last matching display row and falls back when it is removed")
unittest
{
    ReferenceIndex index;
    index.commit(0, `{"event":{"type":"item/started","item_type":"text","item_id":"reply"}}`);
    index.commit(1, `{"event":{"type":"agent/notice","uuid":"shared"}}`);
    index.commit(2, `{"event":{"type":"item/started","item_type":"user_message","uuid":"shared","pending":true}}`);
    auto context = `{"event":{"type":"agent/context","owner":{"kind":"message","id":"shared"}}}`;
    assert(index.commit(3, context).base == Base(1));
    index.commit(4, `{"event":{"type":"item/started","item_type":"user_message","uuid":"shared","is_meta":true,"pending":true}}`);
    assert(index.commit(5, context).base == Base(4));
    assert(index.commit(6, `{"event":{"type":"user_message/consumed","uuid":"shared","consumed_as":"cancelled"}}`).base == Base(2));
    assert(index.commit(7, `{"event":{"type":"user_message/consumed","uuid":"shared","consumed_as":"cancelled"}}`).base == Base(4));
    assert(index.commit(8, context).base == Base(1));
    index.commit(9, `{"event":{"type":"item/abandoned","item_id":"reply"}}`);
    assert(index.commit(10, context).base == Base(1));
}

@("A receipt naming an existing row returns that row and creates nothing")
unittest
{
    auto index = ReferenceIndex("codex");
    assert(index.commit(0, `{"unconfirmedUserEvent":{},"browser_nonce":"client","correlation_id":"original"}`).base == Base(Base.missing));
    assert(index.commit(1, `{"unconfirmedUserEvent":{},"browser_nonce":"client","agent_acked":true,"correlation_id":"changed"}`).base == Base(0));
    assert(index.commit(2, `{"event":{"type":"item/started","item_type":"user_message","uuid":"echo","correlation_id":"original"}}`).base == Base(0));
    assert(index.commit(3, `{"unconfirmedUserEvent":{}}`).base == Base.init);
}

@("A receipt after its echo names the echo")
unittest
{
    auto index = ReferenceIndex("codex");
    assert(index.commit(0, `{"event":{"type":"item/started","item_type":"user_message","uuid":"echo","correlation_id":"client"}}`).base == Base(Base.missing));
    assert(index.commit(1, `{"unconfirmedUserEvent":{},"browser_nonce":"client","correlation_id":"client"}`).base == Base(0));
    assert(index.commit(2, `{"event":{"type":"user_message/consumed","uuid":"echo","consumed_as":"steering"}}`).base == Base(0));
}

@("The configured Claude and Codex drivers resolve receipts without a stored init")
unittest
{
    auto receipt = `{"unconfirmedUserEvent":{},"browser_nonce":"client","correlation_id":"correlated"}`;
    auto claudeEcho = `{"event":{"type":"item/started","item_type":"user_message","uuid":"client"}}`;
    auto codexEcho = `{"event":{"type":"item/started","item_type":"user_message","correlation_id":"correlated"}}`;

    auto claude = ReferenceIndex("claude");
    assert(claude.commit(0, receipt).base == Base(Base.missing));
    assert(claude.commit(1, claudeEcho).base == Base(0));

    auto codex = ReferenceIndex("codex");
    assert(codex.commit(0, receipt).base == Base(Base.missing));
    assert(codex.commit(1, codexEcho).base == Base(0));
}

@("Repeated submissions sharing a nonce resolve and leave in display order")
unittest
{
    ReferenceIndex index;
    auto pending = `{"event":{"type":"item/started","item_type":"user_message","pending":true,"browser_nonce":"shared"}}`;
    auto cancel = `{"event":{"type":"user_message/consumed","consumed_as":"cancelled","correlation_id":"shared"}}`;
    enum count = 2048;
    foreach (seq; 0 .. count)
        assert(index.commit(seq, pending).base == Base.init);
    foreach (seq; 0 .. count)
        assert(index.commit(count + seq, cancel).base == Base(seq));
    assert(index.commit(2 * count, cancel).base == Base(Base.missing));
}

@("Merge removes each row sharing overlapping aliases and preserves the canonical row")
unittest
{
    ReferenceIndex index;
    index.commit(0, `{"event":{"type":"item/started","item_type":"user_message","uuid":"canonical","native_submission_uuid":"alias"}}`);
    index.commit(1, `{"event":{"type":"item/started","item_type":"user_message","uuid":"member","browser_nonce":"alias"}}`);
    index.commit(2, `{"event":{"type":"item/started","item_type":"user_message","uuid":"other","browser_nonce":"alias"}}`);
    assert(index.commit(3, `{"event":{"type":"user_message/merged","uuid":"canonical","merged_uuids":["member","alias","other"]}}`).base == Base(0));
    assert(index.commit(4, `{"event":{"type":"agent/context","owner":{"kind":"message","id":"canonical"},"setup_anchor":"other"}}`).base == Base(0, Base.missing));
    assert(index.commit(5, `{"event":{"type":"item/started","item_type":"user_message","uuid":"other"}}`).base == Base(0, Base.absent, Base.absent, 3));
}

@("Ambiguous Claude transcript UUIDs do not resolve an unbound browser nonce")
unittest
{
    auto index = ReferenceIndex("claude");
    assert(index.commit(0, `{"unconfirmedUserEvent":{},"browser_nonce":"client"}`).base == Base(Base.missing));
    assert(index.commit(1, `{"event":{"type":"item/started","item_type":"user_message","uuid":"client","native_uuid_ambiguous":true}}`).base == Base(Base.missing));
    assert(index.commit(2, `{"event":{"type":"item/started","item_type":"user_message","uuid":"remapped","browser_nonce":"client"}}`).base == Base(0));
}

@("Claude merge removes the member identified by the live echo UUID")
unittest
{
    // Claude 2.1.330 uses the submitted UUID on the member's stdout echo.
    ReferenceIndex index = ReferenceIndex("claude");
    assert(index.commit(0, `{"unconfirmedUserEvent":{},"browser_nonce":"member","native_uuid":"member"}`).base == Base(Base.missing));
    assert(index.commit(1, `{"event":{"type":"item/started","item_type":"user_message","uuid":"member","browser_nonce":"member","is_replay":true}}`).base == Base(0));
    assert(index.commit(2, `{"event":{"type":"item/started","item_type":"user_message","uuid":"canonical"}}`).base == Base(Base.missing));
    assert(index.commit(3, `{"event":{"type":"user_message/merged","uuid":"canonical","merged_uuids":["member"]}}`).base == Base(2));
    assert(index.commit(4, `{"event":{"type":"user_message/consumed","uuid":"member","consumed_as":"removed"}}`).base == Base(Base.missing));
    assert(index.commit(5, `{"event":{"type":"item/started","item_type":"user_message","uuid":"member"}}`).base == Base(2, Base.absent, Base.absent, 3));
    assert(index.commit(6, `{"event":{"type":"user_message/consumed","uuid":"member","consumed_as":"steering"}}`).base == Base(Base.missing));
}

@("A late Claude member stays suppressed when a distinct earlier echo survives")
unittest
{
    auto index = ReferenceIndex("claude");
    assert(index.commit(1, `{"unconfirmedUserEvent":{},"browser_nonce":"n","native_uuid":"M"}`).base == Base(Base.missing));
    assert(index.commit(2, `{"event":{"type":"item/started","item_type":"user_message","uuid":"E","browser_nonce":"n","is_replay":true}}`).base == Base(1));
    assert(index.commit(3, `{"event":{"type":"item/started","item_type":"user_message","uuid":"C","is_replay":true}}`).base == Base(Base.missing));
    assert(index.commit(4, `{"event":{"type":"user_message/merged","uuid":"C","merged_uuids":["M"]}}`).base == Base(3));
    assert(index.commit(5, `{"event":{"type":"item/started","item_type":"user_message","uuid":"M"}}`).base == Base(3, Base.absent, Base.absent, 4));
    assert(index.commit(6, `{"event":{"type":"user_message/consumed","uuid":"M"}}`).base == Base(Base.missing));
    assert(index.commit(7, `{"event":{"type":"user_message/consumed","uuid":"E"}}`).base == Base(2));
}

@("Steering changes the echo lookup identity while retaining the opening merge identity")
unittest
{
    auto index = ReferenceIndex("claude");
    assert(index.commit(1, `{"event":{"type":"item/started","item_type":"user_message","uuid":"first","native_submission_uuid":"wire","pending":true}}`).base == Base.init);
    assert(index.commit(2, `{"event":{"type":"user_message/consumed","uuid":"first","native_uuid":"steered","consumed_as":"steering"}}`).base == Base(1));
    assert(index.commit(3, `{"event":{"type":"item/started","item_type":"user_message","uuid":"canonical"}}`).base == Base(Base.missing));
    assert(index.commit(4, `{"event":{"type":"user_message/merged","uuid":"canonical","merged_uuids":["steered"]}}`).base == Base(3));
    assert(index.commit(5, `{"event":{"type":"user_message/consumed","uuid":"first"}}`).base == Base(1));
    assert(index.commit(6, `{"event":{"type":"user_message/merged","uuid":"canonical","merged_uuids":["wire"]}}`).base == Base(3));
    assert(index.commit(7, `{"event":{"type":"user_message/consumed","uuid":"first"}}`).base == Base(Base.missing));
}

@("Merge ignores receipt and merge identities that a replacement did not carry")
unittest
{
    auto index = ReferenceIndex("claude");
    assert(index.commit(0, `{"unconfirmedUserEvent":{},"browser_nonce":"client","native_uuid":"receipt-alias"}`).base == Base(Base.missing));
    assert(index.commit(1, `{"event":{"type":"item/started","item_type":"user_message","uuid":"member-echo","browser_nonce":"client"}}`).base == Base(0));
    assert(index.commit(2, `{"event":{"type":"user_message/merged","uuid":"member-echo","merged_uuids":["previous-member"]}}`).base == Base(1));
    assert(index.commit(3, `{"event":{"type":"item/started","item_type":"user_message","uuid":"replacement","native_submission_uuid":"member-echo"}}`).base == Base(1));
    assert(index.commit(4, `{"event":{"type":"item/started","item_type":"user_message","uuid":"canonical"}}`).base == Base(Base.missing));
    assert(index.commit(5, `{"event":{"type":"user_message/merged","uuid":"canonical","merged_uuids":["receipt-alias","previous-member","client"]}}`).base == Base(4));
    assert(index.commit(6, `{"event":{"type":"user_message/consumed","uuid":"replacement","consumed_as":"removed"}}`).base == Base(3));
    assert(index.commit(7, `{"event":{"type":"item/started","item_type":"user_message","uuid":"previous-member"}}`).base == Base(4, Base.absent, Base.absent, 5));
    assert(index.commit(8, `{"event":{"type":"user_message/consumed","uuid":"previous-member","consumed_as":"steering"}}`).base == Base(Base.missing));
}

@("Run updates name an owner independent of patch fields")
unittest
{
    ReferenceIndex index;
    index.commit(0, `{"event":{"type":"task/started","task_id":"standalone"}}`);
    index.commit(1, `{"event":{"type":"item/started","item_type":"tool_use","item_id":"launcher"}}`);
    index.commit(2, `{"event":{"type":"task/started","task_id":"native","tool_use_id":"launcher"}}`);
    assert(index.commit(3, `{"event":{"type":"task/updated","task_id":"standalone","is_backgrounded":true}}`).base
        == Base(0));
    assert(index.commit(4, `{"event":{"type":"task/updated","task_id":"native","is_backgrounded":true}}`).base == Base(1));
    assert(index.commit(5, `{"event":{"type":"task/updated","task_id":"native","extras":{}}}`).base == Base(1));
    assert(index.commit(6, `{"event":{"type":"task/updated","task_id":"native","is_backgrounded":false}}`).base == Base(1));
    assert(index.commit(7, `{"event":{"type":"task/updated","task_id":"standalone","extras":{"progress":0}}}`).base == Base(0));
    assert(index.commit(8, `{"event":{"type":"task/updated","task_id":"standalone","status":""}}`).base == Base(0));
    assert(index.commit(9, `{"event":{"type":"task/updated","task_id":"standalone","error":null}}`).base == Base(0));
    assert(index.commit(10, `{"event":{"type":"task/updated","task_id":"unknown"}}`).base == Base(Base.missing));
}

@("Receipts require a nullish parent while echoes match the normalized root")
unittest
{
    ReferenceIndex index;
    assert(index.commit(0, `{"event":{"type":"item/started","item_type":"user_message","parent_tool_use_id":"","browser_nonce":"n"}}`).base
        == Base(Base.missing));
    assert(index.commit(1, `{"unconfirmedUserEvent":{},"browser_nonce":"n"}`).base == Base(Base.missing));
    assert(index.commit(2, `{"event":{"type":"item/started","item_type":"user_message","browser_nonce":"n"}}`).base == Base(1));

    index = ReferenceIndex.init;
    index.commit(0, `{"event":{"type":"item/started","item_type":"user_message","parent_tool_use_id":null,"browser_nonce":"n","pending":true}}`);
    assert(index.commit(1, `{"unconfirmedUserEvent":{},"browser_nonce":"n","agent_acked":true,"native_uuid":"native"}`).base == Base(0));
    assert(index.commit(2, `{"event":{"type":"item/started","item_type":"user_message","parent_tool_use_id":"","uuid":"native"}}`).base
        == Base(Base.missing));
}

@("Shared user reference streams name the expected row origins")
unittest
{
    @JSONPartial static struct Frame
    {
        size_t seq;
        JSONFragment base;
        JSONFragment merge_base;
    }

    @JSONPartial static struct Stream
    {
        string name, driver;
        JSONFragment[] frames;
    }

    foreach (stream; jsonParse!(Stream[])(import("user-reference-streams.json")))
    {
        auto index = ReferenceIndex(stream.driver);
        foreach (envelope; stream.frames)
        {
            auto frame = jsonParse!Frame(envelope.json);
            auto actual = index.commit(frame.seq, envelope.json).base;
            int expected = frame.base.json.length == 0 ? Base.absent
                : frame.base.json == "null" ? Base.missing : jsonParse!int(frame.base.json);
            int merge = frame.merge_base.json.length ? jsonParse!int(frame.merge_base.json) : Base.absent;
            assert(actual == Base(expected, Base.absent, Base.absent, merge), stream.name);
        }
    }
}

unittest
{
    auto index = ReferenceIndex("claude");
    index.commit(0, `{"event":{"type":"item/started","item_type":"text","item_id":"first"}}`);
    index.commit(1, `{"event":{"type":"item/started","item_type":"text","item_id":"second"}}`);
    index.commit(2, `{"event":{"type":"turn/stop","uuid":"root"}}`);
    assert(index.commit(3, `{"event":{"type":"agent/context","owner":{"kind":"message","id":"root"}}}`).base
        == Base(0));
}

@("A late member has a marked null base after its canonical entity ends")
unittest
{
    ReferenceIndex index;
    index.commit(0, `{"event":{"type":"item/started","item_type":"user_message","uuid":"canonical"}}`);
    assert(index.commit(1, `{"event":{"type":"user_message/merged","uuid":"canonical","merged_uuids":["member"]}}`).base == Base(0));
    assert(index.commit(2, `{"event":{"type":"user_message/consumed","uuid":"canonical","consumed_as":"cancelled"}}`).base == Base(0));
    assert(index.commit(3, `{"event":{"type":"item/started","item_type":"user_message","uuid":"member"}}`).base
        == Base(Base.missing, Base.absent, Base.absent, 1));
}

@("Re-originating a receipt twice retains one echo entity")
unittest
{
    ReferenceIndex index;
    index.commit(0, `{"unconfirmedUserEvent":{},"browser_nonce":"client"}`);
    assert(index.commit(1, `{"event":{"type":"item/started","item_type":"user_message","uuid":"echo","browser_nonce":"client"}}`).base == Base(0));
    assert(index.commit(2, `{"event":{"type":"item/started","item_type":"user_message","uuid":"replacement","native_submission_uuid":"echo"}}`).base == Base(1));
    assert(index.users.length == 1 && index.users[0].seq == 2);
    assert(index.users[0].kind == ReferenceIndex.UserKind.echo);
}

@("A sidechain echo cannot re-originate a root merge canonical")
unittest
{
    import std.exception : assertThrown;
    ReferenceIndex index;
    index.commit(0, `{"event":{"type":"item/started","item_type":"user_message","uuid":"canonical"}}`);
    index.commit(1, `{"event":{"type":"user_message/merged","uuid":"canonical","merged_uuids":["member"]}}`);
    assertThrown(index.commit(2, `{"event":{"type":"item/started","item_type":"user_message","uuid":"side","is_sidechain":true,"native_submission_uuid":"canonical"}}`).base);
    assert(index.commit(3, `{"event":{"type":"item/started","item_type":"user_message","uuid":"member"}}`).base == Base(0, Base.absent, Base.absent, 1));
}

@("Context owner and anchor use the most recent visible identity")
unittest
{
    ReferenceIndex index;
    index.commit(0, `{"event":{"type":"agent/notice","uuid":"repeat"}}`);
    index.commit(1, `{"event":{"type":"agent/notice","uuid":"repeat"}}`);
    index.commit(2, `{"event":{"type":"agent/notice","uuid":"owner"}}`);
    assert(index.commit(3, `{"event":{"type":"agent/context","owner":{"kind":"message","id":"repeat"}}}`).base == Base(1));
    assert(index.commit(4, `{"event":{"type":"agent/context","owner":{"kind":"message","id":"owner"},"setup_anchor":"repeat"}}`).base == Base(2, 1));
}

@("Claude persisted send identities come from canonical starts, merges and steering")
unittest
{
    ReferenceIndex index = ReferenceIndex("claude");
    size_t seq;
    auto identities(string envelope, bool hasRaw = false)
    {
        PersistedUserIdentities result;
        index.commit(seq++, envelope, hasRaw, &result);
        return result;
    }

    enum start = `{"event":{"type":"item/started","item_type":"user_message","uuid":"start"}}`;
    assert(identities(start, true) == PersistedUserIdentities("start"));
    assert(identities(start) == PersistedUserIdentities.init);
    assert(identities(`{"event":{"type":"item/started","item_type":"text","uuid":"reply"}}`,
        true) == PersistedUserIdentities.init);
    assert(identities(`{"event":{"type":"user_message/merged","uuid":"survivor","merged_uuids":["first","second"]}}`)
        == PersistedUserIdentities("survivor", ["first", "second"]));
    assert(identities(`{"event":{"type":"user_message/consumed","uuid":"queue","native_uuid":"steered","consumed_as":"steering"}}`)
        == PersistedUserIdentities("steered"));
    assert(identities(`{"event":{"type":"user_message/consumed","uuid":"queue","native_uuid":"cancelled","consumed_as":"cancelled"}}`)
        == PersistedUserIdentities.init);
    assert(identities(`{"unconfirmedUserEvent":{},"browser_nonce":"receipt","native_uuid":"receipt"}`,
        true) == PersistedUserIdentities.init);
    assert(identities(`{"unconfirmedUserEvent":{},"browser_nonce":"receipt","native_uuid":"receipt","event":{"type":"user_message/merged","uuid":"mixed","merged_uuids":["member"]}}`)
        == PersistedUserIdentities("mixed", ["member"]));
}
