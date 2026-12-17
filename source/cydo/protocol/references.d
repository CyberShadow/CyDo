module cydo.protocol.references;

import cydo.foundation.json : JSONFragment, JsonKind, JsonReader, JsonReaderValue, JsonView, storable, toJson;
version (unittest) import cydo.foundation.json : JSONPartial, jsonParse;
import cydo.protocol : AskData, AskString, AskQuestionData, Base;
import cydo.protocol.ask_user_question : AskTool, askTool, decodeAskAnswers, decodeAskQuestions;
import std.algorithm : canFind, sort, startsWith;
import std.container.rbtree : RedBlackTree;
import std.exception : enforce;
import std.typecons : Nullable, nullable;

private struct NoticeView
{
    const(char)[] uuid, type;
}

private struct OwnerView
{
    const(char)[] kind, id;
}

enum EventKind : ubyte
{
    other, userStart, assistantStart, textStart, toolStart, itemDelta, itemOutputDelta, itemCompleted,
    itemResult, itemDenied, itemAbandoned, turnDelta, turnStop, turnResult, userConsumed,
    receipt, sessionInit, sessionMetadata, userOrigin
}

enum UserConsumption : ubyte { confirm, remove, steering }

enum EventFlag : ubyte
{
    nested = 1 << 0,
    meta = 1 << 1,
    synthetic = 1 << 2,
    sidechain = 1 << 3,
    pending = 1 << 4,
    ask = 1 << 5,
    hasInput = 1 << 6,
    hasText = 1 << 7,
}

// User starts reuse the bits that describe other event kinds.
private enum UserFlag : ubyte
{
    compactSummary = EventFlag.ask,
    replay = EventFlag.hasInput,
    steering = EventFlag.hasText,
}

struct EventFacts
{
    EventKind kind;
    ubyte flags;

    bool isAssistantStart() const
    {
        return kind == EventKind.assistantStart || kind == EventKind.textStart || kind == EventKind.toolStart;
    }

    bool isConversationUser() const
    {
        return kind == EventKind.userStart &&
            !(flags & (EventFlag.nested | EventFlag.meta | EventFlag.synthetic |
                EventFlag.sidechain | EventFlag.pending));
    }

    bool isCompactSummary() const
    {
        assert(kind == EventKind.userStart);
        return (flags & UserFlag.compactSummary) != 0;
    }

    bool isReplayUser() const
    {
        assert(kind == EventKind.userStart);
        return (flags & UserFlag.replay) != 0;
    }

    bool isSteeringUser() const
    {
        assert(kind == EventKind.userStart);
        return (flags & UserFlag.steering) != 0;
    }
}

static assert(EventFacts.sizeof == 2);

private struct ProbeView
{
    const(char)[] type, item_type, item_id, tool_use_id, task_id, run_id;
    Nullable!(const(char)[]) parent_tool_use_id, native_origin;
    const(char)[] uuid, native_uuid, native_submission_uuid, browser_nonce, correlation_id;
    const(char)[] consumed_as, agent, setup_anchor, name, tool_server, delta_type;
    JsonView input, content, tool_result;
    bool hasInput, hasText;
    bool is_error;
    OwnerView owner;
    NoticeView notice;
    bool pending, is_replay, is_sidechain, is_meta, is_synthetic, native_uuid_ambiguous;
    bool isCompactSummary, is_steering;

    const(char)[] parentScope() const pure
    {
        if (parent_tool_use_id.isNull) return null;
        auto parent = parent_tool_use_id.get;
        return parent.length ? parent : null;
    }
}

private struct EnvelopeView
{
    ProbeView event;
    bool hasUnconfirmedUserEvent;
    const(char)[] browser_nonce, native_uuid, correlation_id;
}

private const(char)[] readStringSlice(ref JsonReaderValue value)
{
    if (value.type == JsonKind.null_)
        return null;
    return value.get!(const(char)[]);
}

private Nullable!(const(char)[]) readNullableStringSlice(ref JsonReaderValue value)
{
    if (value.type == JsonKind.null_)
        return Nullable!(const(char)[]).init;
    return nullable(value.get!(const(char)[]));
}

private string ownString(const(char)[] value) pure
{
    if (value is null) return null;
    return value.length ? value.idup : "";
}

private JSONFragment readFragment(JsonView value)
{
    return value.type == JsonKind.missing ? JSONFragment.init : JSONFragment(value.raw.idup);
}

private void readOwner(ref JsonReaderValue obj, ref OwnerView owner)
{
    foreach (key, value; obj)
    {
        switch (key.get!(const(char)[]))
        {
        case "kind": owner.kind = readStringSlice(value); break;
        case "id": owner.id = readStringSlice(value); break;
        default:
            throw new Exception("Unknown field in ContextTarget: " ~ key.get!string);
        }
    }
}

private void readNotice(ref JsonReaderValue obj, ref NoticeView notice)
{
    foreach (key, value; obj)
    {
        switch (key.get!(const(char)[]))
        {
        case "uuid": notice.uuid = readStringSlice(value); break;
        case "type": notice.type = readStringSlice(value); break;
        default: break;
        }
    }
}

private void readProbe(ref JsonReaderValue obj, ref ProbeView probe)
{
    foreach (key, value; obj)
    {
        switch (key.get!(const(char)[]))
        {
        case "type": probe.type = readStringSlice(value); break;
        case "item_type": probe.item_type = readStringSlice(value); break;
        case "item_id": probe.item_id = readStringSlice(value); break;
        case "tool_use_id": probe.tool_use_id = readStringSlice(value); break;
        case "task_id": probe.task_id = readStringSlice(value); break;
        case "run_id": probe.run_id = readStringSlice(value); break;
        case "parent_tool_use_id": probe.parent_tool_use_id = readNullableStringSlice(value); break;
        case "native_origin": probe.native_origin = readNullableStringSlice(value); break;
        case "uuid": probe.uuid = readStringSlice(value); break;
        case "native_uuid": probe.native_uuid = readStringSlice(value); break;
        case "native_submission_uuid": probe.native_submission_uuid = readStringSlice(value); break;
        case "browser_nonce": probe.browser_nonce = readStringSlice(value); break;
        case "correlation_id": probe.correlation_id = readStringSlice(value); break;
        case "consumed_as": probe.consumed_as = readStringSlice(value); break;
        case "agent": probe.agent = readStringSlice(value); break;
        case "setup_anchor": probe.setup_anchor = readStringSlice(value); break;
        case "name": probe.name = readStringSlice(value); break;
        case "tool_server": probe.tool_server = readStringSlice(value); break;
        case "delta_type": probe.delta_type = readStringSlice(value); break;
        case "input":
            probe.input = storable(value);
            probe.hasInput = value.type != JsonKind.null_;
            break;
        case "content": probe.content = storable(value); break;
        case "tool_result": probe.tool_result = storable(value); break;
        case "text": probe.hasText = value.type != JsonKind.null_; break;
        case "is_error": probe.is_error = value.get!bool; break;
        case "owner": readOwner(value, probe.owner); break;
        case "notice": readNotice(value, probe.notice); break;
        case "pending": probe.pending = value.get!bool; break;
        case "is_replay": probe.is_replay = value.get!bool; break;
        case "is_sidechain": probe.is_sidechain = value.get!bool; break;
        case "is_meta": probe.is_meta = value.get!bool; break;
        case "is_synthetic": probe.is_synthetic = value.get!bool; break;
        case "native_uuid_ambiguous": probe.native_uuid_ambiguous = value.get!bool; break;
        case "isCompactSummary": probe.isCompactSummary = value.get!bool; break;
        case "is_steering": probe.is_steering = value.get!bool; break;
        default: break;
        }
    }
}

private EnvelopeView readEnvelope(scope const(char)[] raw)
{
    EnvelopeView envelope;
    auto reader = JsonReader(raw);
    foreach (key, value; reader.root)
    {
        switch (key.get!(const(char)[]))
        {
        case "event": readProbe(value, envelope.event); break;
        case "unconfirmedUserEvent": envelope.hasUnconfirmedUserEvent = true; break;
        case "browser_nonce": envelope.browser_nonce = readStringSlice(value); break;
        case "native_uuid": envelope.native_uuid = readStringSlice(value); break;
        case "correlation_id": envelope.correlation_id = readStringSlice(value); break;
        default: break;
        }
    }
    return envelope;
}

private EventFacts eventFacts(ref const EnvelopeView envelope) pure
{
    const event = &envelope.event;
    EventKind kind;
    switch (event.type)
    {
    case "item/started":
        switch (event.item_type)
        {
        case "user_message": kind = EventKind.userStart; break;
        case "text": kind = EventKind.textStart; break;
        case "tool_use": kind = EventKind.toolStart; break;
        default: kind = EventKind.assistantStart; break;
        }
        break;
    case "item/delta":
        kind = event.delta_type == "output_delta" || event.delta_type == "stdin_delta"
            ? EventKind.itemOutputDelta : EventKind.itemDelta;
        break;
    case "item/completed": kind = EventKind.itemCompleted; break;
    case "item/result": kind = EventKind.itemResult; break;
    case "item/denied": kind = EventKind.itemDenied; break;
    case "item/abandoned": kind = EventKind.itemAbandoned; break;
    case "turn/delta": kind = EventKind.turnDelta; break;
    case "user_message/consumed": kind = EventKind.userConsumed; break;
    case "user_message/origin": kind = EventKind.userOrigin; break;
    case "": if (envelope.hasUnconfirmedUserEvent) kind = EventKind.receipt; break;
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
        | (event.pending ? EventFlag.pending : 0)
        | (kind == EventKind.userStart && event.isCompactSummary ? UserFlag.compactSummary : 0)
        | (kind == EventKind.userStart && event.is_replay ? UserFlag.replay : 0)
        | (kind == EventKind.userStart && event.is_steering ? UserFlag.steering : 0)
        // The driver-independent candidate is sufficient here. Only the
        // index publishes decoded asks, after resolving the actual driver.
        | (kind == EventKind.toolStart && event.name == "AskUserQuestion" &&
            (!event.tool_server.length || event.tool_server == "cydo") ? EventFlag.ask : 0)
        | ((kind == EventKind.toolStart || kind == EventKind.itemCompleted) &&
            event.hasInput ? EventFlag.hasInput : 0)
        | ((kind == EventKind.textStart || kind == EventKind.itemCompleted) &&
            event.hasText ? EventFlag.hasText : 0)));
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

    Nullable!Entry first(K)(K key)
    {
        if (auto bucket = key in buckets) return nullable(bucket.front);
        return Nullable!Entry.init;
    }

    Nullable!Entry last(K)(K key)
    {
        if (auto bucket = key in buckets) return nullable(bucket.back);
        return Nullable!Entry.init;
    }
}

/// No map stores an origin that a later event can change. User rows are
/// referenced by entity id and stamped with their current origin. Item and
/// run origins are immutable for the entity's lifetime.
// Rows append at their creation sequence, except user echoes inserted
// immediately before a streaming row. Echoes there retain insertion order.
package(cydo) struct DisplayOrder
{
    size_t position;
    size_t insertion = size_t.max;

    bool before(DisplayOrder other) const
    {
        return position < other.position ||
            (position == other.position && insertion < other.insertion);
    }
}

struct ReferenceIndex
{
    private alias absent = Base.absent;
    private alias missing = Base.missing;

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
        AskTool ask;
        Nullable!(AskQuestionData[]) questions;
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

    private void closeStream(const(char)[] scopeId)
    {
        if (auto row = scopeId in streams)
        {
            auto assistantRow = &assistantRows[*row];
            assistantRow.streaming = false;
            streams.remove(assistantRow.scopeId);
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

    private int messageOrigin(const(char)[] id)
    {
        auto last = messages.last(id);
        return last.isNull ? missing : cast(int) last.get.value;
    }

    private int toolOrigin(const(char)[] id)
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


    private struct User
    {
        size_t id, seq;
        DisplayOrder order;
        string uuid, nativeSubmission, originSubmission, nonce, correlation, parent, expectedNative;
        bool pending, provisional, sidechain, echoPending, hasParent;
        Positioned position() const
        {
            return Positioned(order, id);
        }
    }

    private enum Identity { uuid, submission, nonce, correlation, expected, unboundNonce }
    private enum Match { scoped, pending, global, receipt, origin }

    private struct UserKey
    {
        Identity kind;
        Match match;
        string parent, value;
        bool sidechain;
    }

    private User[size_t] users;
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
        add(Identity.uuid, Match.origin, user.uuid, user.originSubmission);
        add(Identity.nonce, Match.global, user.nonce);
        if (!user.hasParent && !user.sidechain)
        {
            add(Identity.nonce, Match.receipt, user.nonce);
            add(Identity.uuid, Match.receipt, user.uuid);
            add(Identity.submission, Match.receipt, user.nativeSubmission);
            add(Identity.correlation, Match.receipt, user.correlation);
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

    private void findFirst(ref int best, Identity kind, Match match, string value, string parent = null, bool sidechain = false)
    {
        auto candidate = firstUser(kind, match, value, parent, sidechain);
        if (candidate != missing && (best == missing || users[candidate].order.before(users[best].order)))
            best = candidate;
    }

    private int[] promoteReplayUsers()
    {
        // Every visited row changes state and leaves this set.
        auto pending = replayPending;
        replayPending = null;
        int[] confirmed;
        foreach (id, _; pending)
        {
            auto row = users[id];
            confirmed ~= cast(int) row.seq;
            row.echoPending = row.pending = false;
            updateUser(users[id], row);
        }
        sort(confirmed);
        return confirmed;
    }

    private Base commitReceipt(size_t seq, ref const EnvelopeView receipt)
    {
        if (!receipt.browser_nonce.length && !receipt.native_uuid.length)
            return Base.init;

        auto nonce = ownString(receipt.browser_nonce);
        auto nativeUuid = ownString(receipt.native_uuid);
        auto correlation = ownString(receipt.correlation_id);
        int previous = missing;
        findFirst(previous, Identity.nonce, Match.receipt, nonce);
        findFirst(previous, Identity.uuid, Match.receipt, nativeUuid);
        findFirst(previous, Identity.submission, Match.receipt, nativeUuid);
        findFirst(previous, Identity.correlation, Match.receipt, correlation);
        if (previous != missing)
            return Base(cast(int) users[previous].seq);

        addUser(User(seq: seq, order: DisplayOrder(seq), nativeSubmission: nativeUuid,
            originSubmission: nativeUuid,
            nonce: nonce, correlation: correlation,
            pending: true, provisional: true));
        return Base(missing);
    }

    package(cydo) bool hasPendingUserNonce(string nonce)
    {
        return firstUser(Identity.nonce, Match.pending, nonce) != missing;
    }

    private int matchingEcho(ref const User echo, bool nativeUuidAmbiguous, string parent, bool sidechain)
    {
        auto match = echo.nativeSubmission.length ? Match.scoped : Match.pending;
        int previous = missing;
        findFirst(previous, Identity.uuid, match, echo.nativeSubmission, parent, sidechain);
        findFirst(previous, Identity.nonce, match, echo.nonce, parent, sidechain);
        findFirst(previous, Identity.expected, match, echo.uuid, parent, sidechain);
        findFirst(previous, Identity.submission, match, echo.uuid, parent, sidechain);
        auto driver = sessionDriver.length ? sessionDriver : configuredDriver;
        if (driver == "codex")
            findFirst(previous, Identity.correlation, match, echo.correlation, parent, sidechain);
        if (driver == "claude" && !nativeUuidAmbiguous)
            findFirst(previous, Identity.unboundNonce, match, echo.uuid, parent, sidechain);

        return previous;
    }

    private Base commitUser(size_t seq, ref const ProbeView e)
    {
        const dependent = !e.pending && !e.uuid.startsWith("enqueue-");

        auto parent = ownString(e.parentScope);
        auto stream = e.is_meta ? null : parent in streams;
        auto order = stream ? DisplayOrder(*stream, seq) : DisplayOrder(seq);
        auto base = Base(row: stream ? cast(int) *stream : absent);
        auto nativeSubmission = ownString(e.native_submission_uuid);
        User echo = User(seq: seq, order: order, uuid: ownString(e.uuid), nativeSubmission: nativeSubmission,
            originSubmission: nativeSubmission,
            nonce: ownString(e.browser_nonce), correlation: ownString(e.correlation_id),
            parent: parent, pending: e.pending, sidechain: e.is_sidechain,
            hasParent: !e.parent_tool_use_id.isNull);

        if (!dependent)
        {
            addUser(echo);
            return base;
        }

        enforce(!e.is_sidechain || matchingEcho(echo, e.native_uuid_ambiguous, null, false) == missing,
            "Sidechain echo claims a root submission");
        auto previous = matchingEcho(echo, e.native_uuid_ambiguous, parent, e.is_sidechain);

        if (previous != missing)
        {
            auto row = users[previous];
            echo.echoPending = e.is_replay && row.pending;
            echo.pending = echo.echoPending;
            base.echoPending = echo.echoPending;
            if (e.native_submission_uuid is null)
                echo.originSubmission = row.originSubmission;
            echo.id = row.id;
            updateUser(users[previous], echo);
            base.primary = cast(int) row.seq;
            return base;
        }
        addUser(echo);
        base.primary = missing;
        return base;
    }

    struct CommitResult
    {
        Base base;
        EventFacts facts;
        UserConsumption consumption;
        Nullable!string nativeOrigin;
    }

    static EventFacts classify(scope const(char)[] raw)
    {
        if (raw.length == 0 || raw[0] != '{') return EventFacts.init;
        auto envelope = readEnvelope(raw);
        return eventFacts(envelope);
    }

    CommitResult commit(size_t seq, scope const(char)[] raw, bool indexRawUser = false,
        scope string* persistedUserUuid = null)
    {
        // HistoryStore also accepts opaque entries in its unit fixtures.
        if (raw.length == 0 || raw[0] != '{') return CommitResult.init;
        auto envelope = readEnvelope(raw);
        CommitResult result;
        result.facts = eventFacts(envelope);
        if (result.facts.kind == EventKind.userStart || result.facts.kind == EventKind.userConsumed ||
            result.facts.kind == EventKind.userOrigin)
            if (!envelope.event.native_origin.isNull)
                result.nativeOrigin = nullable(ownString(envelope.event.native_origin.get));
        result.base = commitEnvelope(seq, envelope, indexRawUser, persistedUserUuid, result.consumption);
        return result;
    }

    private Base commitEnvelope(size_t seq, ref EnvelopeView envelope, bool indexRawUser,
        scope string* persistedUserUuid, ref UserConsumption consumption)
    {
        auto event = &envelope.event;
        // Canonical events take precedence for identity lookup, even when a
        // receipt is also present. Display references keep their own precedence.
        if (persistedUserUuid !is null)
            switch (event.type)
            {
            case "item/started":
                if (indexRawUser && event.item_type == "user_message")
                    *persistedUserUuid = ownString(event.uuid);
                break;
            case "user_message/consumed":
                if (event.consumed_as == "steering")
                    *persistedUserUuid = ownString(event.native_uuid);
                break;
            default:
                break;
            }
        if (envelope.hasUnconfirmedUserEvent)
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
            auto key = RunKey(ownString(event.task_id), ownString(event.run_id));
            auto start = key in standaloneRuns;
            auto launcher = toolOwners.first(key);
            return Base(start is null ? missing : cast(int) *start, absent,
                launcher.isNull ? missing : cast(int) launcher.get);
        }
        if (event.type == "item/started" && event.item_type == "user_message")
            return commitUser(seq, *event);
        Base base;
        base.primary = commitEvent(seq, *event, base, consumption);
        return base;
    }

    private int commitNotice(size_t seq, string uuid)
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
            return cast(int) row;
        }
        addMessageIdentity(uuid, DisplayOrder(seq), seq);
        return missing;
    }

    private void commitAskInput(ref Item item, JSONFragment input, ref Base base)
    {
        item.questions = decodeAskQuestions(input);
        if (!item.questions.isNull)
            base.ask = JSONFragment(toJson(AskData(questions: item.questions)));
    }

    private int commitEvent(size_t seq, ref ProbeView e, ref Base base, ref UserConsumption consumption)
    {
        auto parent = e.parentScope;
        switch (e.type)
        {
            case "session/init":
                if (e.agent.length) sessionDriver = ownString(e.agent);
                return absent;
            case "turn/delta":
                if (auto row = parent in streams) base.row = cast(int) *row;
                else base.row = missing;
                return absent;
            case "turn/stop":
                base.row = missing;
                if (auto row = parent in streams)
                {
                    base.row = cast(int) *row;
                    if (e.uuid.length)
                    {
                        auto uuid = ownString(e.uuid);
                        // The stop names a row that was created by its opener.
                        // Revisit nested row cuts when virtual subagents
                        // (cydo/54822) can each have their own task stream.
                        addMessageIdentity(uuid, DisplayOrder(*row), *row);
                        assistantRows[*row].contextIds[uuid] = true;
                    }
                    closeStream(parent);
                }
                return absent;
            case "turn/result":
                if (auto row = null in streams) base.row = cast(int) *row;
                else base.row = missing;
                closeStream(null);
                return absent;
            case "agent/command_output":
            case "session/compacted":
                addMessageIdentity(ownString(e.uuid), DisplayOrder(seq), seq);
                return absent;
            case "agent/notice":
                base.row = commitNotice(seq, ownString(e.uuid));
                return absent;
            case "turn/retracted":
                base.row = commitNotice(seq, e.notice.type == "agent/notice" ? ownString(e.notice.uuid) : null);
                return absent;
            case "agent/unrecognized":
            case "cydo/task_diagnostic":
                base.row = commitNotice(seq, null);
                return absent;
            case "item/started":
                if (!parent.length && !e.is_sidechain &&
                    (e.item_type == "text" || e.item_type == "thinking" || e.item_type == "tool_use"))
                    base.confirmed = promoteReplayUsers();
                auto stream = parent in streams;
                size_t row;
                if (stream)
                    row = *stream;
                else
                {
                    auto ownedParent = ownString(parent);
                    row = streams[ownedParent] = seq;
                    assistantRows[row] = AssistantRow(scopeId: ownedParent);
                }
                if (e.uuid.length)
                {
                    auto uuid = ownString(e.uuid);
                    addMessageIdentity(uuid, DisplayOrder(row), row);
                    assistantRows[row].contextIds[uuid] = true;
                }
                auto blocks = &assistantRows[row].blocks;
                auto prior = e.item_id in *blocks;
                Item item = prior ? *prior : Item(seq, row, e.item_type == "tool_use");
                if (!prior && item.tool && e.name == "AskUserQuestion")
                    item.ask = askTool("AskUserQuestion", ownString(e.tool_server),
                        sessionDriver.length ? sessionDriver : configuredDriver);
                if (item.ask != AskTool.none && e.hasInput)
                    commitAskInput(item, readFragment(e.input), base);
                if (prior)
                {
                    *prior = item;
                    if (auto current = e.item_id in items)
                        *current = item;
                    else
                        items[ownString(e.item_id)] = item;
                }
                else
                {
                    auto ownedId = ownString(e.item_id);
                    (*blocks)[ownedId] = items[ownedId] = item;
                }
                base.row = cast(int) row;
                return prior ? cast(int) prior.seq : absent;
            case "item/abandoned":
                if (auto current = e.item_id in items)
                {
                    auto item = *current;
                    auto row = item.row in assistantRows;
                    auto itemId = ownString(e.item_id);
                    enforce(!row.scopeId.length, "Nested item abandonment for " ~ itemId);
                    row.blocks.remove(itemId);
                    removeRun(item.seq);
                    items.remove(itemId);
                    if (!row.blocks.length && !row.embeddedBlocks)
                    {
                        if (row.streaming) streams.remove(row.scopeId);
                        foreach (id, _; row.contextIds) removeMessageIdentity(id, DisplayOrder(item.row));
                        assistantRows.remove(item.row);
                    }
                    return cast(int) item.seq;
                }
                return missing;
            case "item/completed":
                if (auto item = e.item_id in items)
                {
                    if (item.ask != AskTool.none && e.hasInput)
                    {
                        commitAskInput(*item, readFragment(e.input), base);
                        *(e.item_id in assistantRows[item.row].blocks) = *item;
                    }
                    return cast(int) item.seq;
                }
                return missing;
            case "item/result":
                if (auto item = e.item_id in items)
                {
                    if (!item.questions.isNull && !e.is_error)
                    {
                        Nullable!AskString comment;
                        auto answers = decodeAskAnswers(item.ask, item.questions.get,
                            readFragment(e.content), readFragment(e.tool_result), comment);
                        base.ask = JSONFragment(toJson(AskData(answers: nullable(answers), comment: comment)));
                    }
                    return cast(int) item.seq;
                }
                return missing;
            case "item/delta":
            case "item/denied":
            case "item/permission":
                if (auto item = e.item_id in items) return cast(int) item.seq;
                return missing;
            case "cydo/item_enriched":
                return toolOrigin(e.item_id);
            case "task/started":
            {
                auto key = RunKey(ownString(e.task_id), ownString(e.run_id));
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
            }
            case "task/updated":
            {
                auto key = RunKey(ownString(e.task_id), ownString(e.run_id));
                auto owner = toolOwners.first(key);
                if (!owner.isNull) return cast(int) owner.get;
                if (auto start = key in standaloneRuns) return cast(int) *start;
                return missing;
            }
            case "user_message/origin":
            {
                const id = firstUser(Identity.uuid, Match.origin, ownString(e.uuid), ownString(e.native_uuid));
                return id == missing ? missing : cast(int) users[id].seq;
            }
            case "user_message/consumed":
                int id = missing;
                findFirst(id, Identity.uuid, Match.global, ownString(e.uuid));
                findFirst(id, Identity.nonce, Match.global, ownString(e.correlation_id));
                if (id == missing) return missing;
                auto row = users[id];
                auto target = cast(int) row.seq;
                if (e.consumed_as == "cancelled" ||
                    (e.consumed_as == "turn_start" && e.native_uuid.length &&
                     e.native_uuid != e.uuid && row.uuid.startsWith("enqueue-")))
                {
                    consumption = UserConsumption.remove;
                    removeUser(id);
                    return target;
                }

                row.pending = row.echoPending = false;
                auto nativeUuid = ownString(e.native_uuid);
                if (row.provisional)
                {
                    row.expectedNative = nativeUuid;
                    row.provisional = nativeUuid.length != 0;
                }
                if (e.consumed_as == "steering")
                {
                    consumption = UserConsumption.steering;
                    row.nativeSubmission = row.originSubmission = nativeUuid;
                }
                updateUser(users[id], row);
                return target;
            default:
                return absent;
        }
    }
}

@("Replay facts classify event kinds independently of display references")
unittest
{
    static struct Case { string raw; EventKind kind; ubyte flags; }
    Case[] cases = [
        Case(`{"event":{"type":"item/started","item_type":"user_message"}}`, EventKind.userStart),
        Case(`{"event":{"type":"item/started","item_type":"tool_use"}}`, EventKind.toolStart),
        Case(`{"event":{"type":"item/started"}}`, EventKind.assistantStart),
        Case(`{"event":{"type":"turn/stop"}}`, EventKind.turnStop),
        Case(`{"event":{"type":"turn/result"}}`, EventKind.turnResult),
        Case(`{"event":{"type":"session/init"}}`, EventKind.sessionInit),
        Case(`{"event":{"type":"session/metadata"}}`, EventKind.sessionMetadata),
        Case(`{"event":{"type":"session/init"},"unconfirmedUserEvent":{}}`, EventKind.sessionInit),
        Case(`{"unconfirmedUserEvent":{"type":"session/init","pending":true}}`, EventKind.receipt),
        Case(`{"type":"session/init"}`, EventKind.other),
        Case("opaque", EventKind.other),
        Case(`{"event":{"type":"item/started","item_type":"text","text":"` ~ "\xFF" ~ `"}}`,
            EventKind.textStart, EventFlag.hasText),
    ];
    ReferenceIndex index;
    foreach (seq, test; cases)
    {
        const expected = EventFacts(test.kind, test.flags);
        const facts = ReferenceIndex.classify(test.raw);
        assert(facts == expected, test.raw);
        assert(index.commit(seq, test.raw).facts == expected, test.raw);
        assert(facts.isConversationUser == (test.kind == EventKind.userStart), test.raw);
    }
}

@("Replay user facts carry outline flags independently of eligibility")
unittest
{
    enum raw = `{"event":{"type":"item/started","item_type":"user_message",`
        ~ `"isCompactSummary":true,"is_replay":true,"is_steering":true}}`;
    auto facts = ReferenceIndex.classify(raw);
    assert(facts.isCompactSummary && facts.isReplayUser && facts.isSteeringUser);
    assert(facts.isConversationUser);
    ReferenceIndex index;
    assert(index.commit(0, raw).facts == facts);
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
    const expected = EventFacts(EventKind.textStart, EventFlag.nested);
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
    assert(commit(start) == original);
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

@("User row references follow receipts, echoes, queue removal")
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
    assert(index.commit(2, `{"event":{"type":"item/started","item_type":"tool_use","item_id":"tool"}}`).base == Base(row: 2));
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
    assert(index.commit(3, `{"event":{"type":"item/started","item_type":"user_message","uuid":"echo","browser_nonce":"shared"}}`).base == Base(primary: 2, row: 0));
    assert(index.commit(4, `{"event":{"type":"agent/context","owner":{"kind":"message","id":"echo"},"setup_anchor":"queued"}}`).base
        == Base(3, Base.missing));
    assert(index.commit(5, `{"event":{"type":"user_message/consumed","correlation_id":"shared","consumed_as":"cancelled"}}`).base == Base(3));
    assert(index.commit(6, `{"event":{"type":"user_message/consumed","correlation_id":"shared","consumed_as":"cancelled"}}`).base == Base(1));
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

@("Ambiguous Claude transcript UUIDs do not resolve an unbound browser nonce")
unittest
{
    auto index = ReferenceIndex("claude");
    assert(index.commit(0, `{"unconfirmedUserEvent":{},"browser_nonce":"client"}`).base == Base(Base.missing));
    assert(index.commit(1, `{"event":{"type":"item/started","item_type":"user_message","uuid":"client","native_uuid_ambiguous":true}}`).base == Base(Base.missing));
    assert(index.commit(2, `{"event":{"type":"item/started","item_type":"user_message","uuid":"remapped","browser_nonce":"client"}}`).base == Base(0));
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

@("Shared AskUserQuestion vectors publish data on the input commit and result")
unittest
{
    import std.json : JSONOptions, parseJSON;

    static struct Expected
    {
        JSONFragment questions, answers, comment;
    }

    static struct Vector
    {
        string name, driver;
        JSONFragment[] events;
        Expected expected;
    }

    foreach (vector; jsonParse!(Vector[])(import("ask-user-question-vectors.json"))
        ~ jsonParse!(Vector[])(import("ask-comment-vectors.json")))
    {
        auto index = ReferenceIndex(vector.driver);
        foreach (seq, event; vector.events)
        {
            auto parsed = parseJSON(event.json, JSONOptions.strictParsing);
            auto eventType = parsed["type"].str;
            auto hasInput = ("input" in parsed) !is null;
            auto actual = index.commit(seq, `{"event":` ~ event.json ~ "}").base.ask;
            const(char)[] expected;
            if ((eventType == "item/started" || eventType == "item/completed")
                && hasInput && vector.expected.questions.json.length)
                expected = `{"questions":` ~ vector.expected.questions.json ~ "}";
            if (eventType == "item/result" && vector.expected.answers.json.length)
                expected = `{"answers":` ~ vector.expected.answers.json
                    ~ (vector.expected.comment.json.length ? `,"comment":` ~ vector.expected.comment.json : "") ~ "}";
            assert((actual.json.length > 0) == (expected.length > 0), vector.name ~ " " ~ eventType);
            if (expected.length)
                assert(parseJSON(actual.json, JSONOptions.strictParsing).toString() ==
                    parseJSON(expected, JSONOptions.strictParsing).toString(), vector.name ~ " " ~ eventType ~ ": " ~ actual.json);
        }
    }
}

@("New history items publish ask data according to the shared identity table")
unittest
{
    static struct Case { string name, server, driver, expected; }
    foreach (test; jsonParse!(Case[])(import("ask-identity-vectors.json")))
    {
        auto index = ReferenceIndex(test.driver);
        auto event = `{"event":{"type":"item/started","item_type":"tool_use","item_id":"ask","name":`
            ~ toJson(test.name) ~ `,"tool_server":` ~ toJson(test.server ? test.server : "")
            ~ `,"input":{"questions":[]}}}`;
        auto expected = test.expected == "none" ? "" : `{"questions":[]}`;
        assert(index.commit(0, event).base.ask.json == expected);

        auto fallback = !test.driver.length ? "" : test.driver == "claude" ? "codex" : "claude";
        auto explicitDriver = ReferenceIndex(fallback);
        explicitDriver.commit(0, `{"event":{"type":"session/init","agent":` ~ toJson(test.driver) ~ "}}");
        assert(explicitDriver.commit(1, event).base.ask.json == expected);
    }
}

@("Ask data follows the original item and each input commit")
unittest
{
    enum input = `{"questions":[{"question":"Choose","options":[]}]}`;
    enum start = `{"type":"item/started","item_type":"tool_use","item_id":"ask","name":"AskUserQuestion"`;
    enum duplicate = `{"type":"item/started","item_type":"text","item_id":"ask","name":"Read","tool_server":"other"`;
    enum complete = `{"type":"item/completed","item_id":"ask"`;
    enum result = `{"type":"item/result","item_id":"ask","content":"","tool_result":{"answers":{"Choose":"yes","Replace":"new"}}`;
    enum questions = input;
    enum replacement = `{"questions":[{"question":"Replace","options":[]}]}`;

    foreach (update; [duplicate, complete])
        foreach (newInput; [replacement, `{"questions":false}`, "null", ""])
        {
            auto index = ReferenceIndex("claude");
            Base commit(size_t seq, string event)
            {
                return index.commit(seq, `{"event":` ~ event ~ "}").base;
            }
            assert(commit(0, start ~ `,"input":` ~ input ~ "}").ask.json == questions);
            auto updateBase = commit(1, update ~ (newInput.length ? `,"input":` ~ newInput : "") ~ "}");
            assert(updateBase.primary == 0);
            assert(updateBase.ask.json == (newInput == replacement ? replacement : ""));
            assert(!commit(2, result ~ `,"is_error":true}`).ask.json.length);
            auto answers = commit(3, result ~ "}").ask.json;
            assert(answers == (newInput == `{"questions":false}` ? ""
                : newInput == replacement ? `{"answers":[{"joined":"new"}]}` : `{"answers":[{"joined":"yes"}]}`));
        }

    auto index = ReferenceIndex("codex");
    assert(!index.commit(0, `{"event":{"type":"item/started","item_type":"tool_use","item_id":"ask","name":"Read"}}`).base.ask.json.length);
    index.commit(1, `{"event":{"type":"session/init","agent":"claude"}}`);
    auto existing = index.commit(2, `{"event":` ~ start ~ `,"tool_server":"cydo","input":` ~ input ~ "}}").base;
    assert(existing.primary == 0 && !existing.ask.json.length);
    assert(!index.commit(3, `{"event":` ~ result ~ "}}").base.ask.json.length);
    assert(index.commit(4, `{"event":{"type":"item/started","item_type":"tool_use","item_id":"new","name":"AskUserQuestion","input":` ~ input ~ "}}").base.ask.json == questions);
    index.commit(5, `{"event":{"type":"session/init","agent":"codex"}}`);
    auto fresh = index.commit(6, `{"event":{"type":"item/started","item_type":"tool_use","item_id":"later","name":"AskUserQuestion","input":` ~ input ~ "}}").base;
    assert(fresh.primary == Base.absent && !fresh.ask.json.length);
    auto existingAsk = index.commit(7, `{"event":{"type":"item/completed","item_id":"new","input":` ~ replacement ~ "}}").base;
    assert(existingAsk.primary == 4 && existingAsk.ask.json == replacement);
    auto existingAnswer = index.commit(8, `{"event":{"type":"item/result","item_id":"new","content":"","tool_result":{"answers":{"Replace":"new"}}}}`).base;
    assert(existingAnswer.primary == 4 && existingAnswer.ask.json == `{"answers":[{"joined":"new"}]}`);
}

@("Shared user reference streams name the expected row origins")
unittest
{
    @JSONPartial static struct Frame
    {
        size_t seq;
        JSONFragment base;
        JSONFragment row_base, echo_pending, confirmed_bases;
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
            assert(Base.wire(actual.primary).json == frame.base.json, stream.name);
            assert(Base.wire(actual.row).json == frame.row_base.json, stream.name);
            assert(Base.wire(actual.echoPending).json == frame.echo_pending.json, stream.name);
            assert(Base.wire(actual.confirmed).json == frame.confirmed_bases.json, stream.name);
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

@("Re-originating a receipt twice retains one echo entity")
unittest
{
    ReferenceIndex index;
    index.commit(0, `{"unconfirmedUserEvent":{},"browser_nonce":"client"}`);
    assert(index.commit(1, `{"event":{"type":"item/started","item_type":"user_message","uuid":"echo","browser_nonce":"client"}}`).base == Base(0));
    assert(index.commit(2, `{"event":{"type":"item/started","item_type":"user_message","uuid":"replacement","native_submission_uuid":"echo"}}`).base == Base(1));
    assert(index.users.length == 1 && index.users[0].seq == 2);
}

@("A sidechain echo cannot re-originate a root user")
unittest
{
    import std.exception : assertThrown;
    ReferenceIndex index;
    index.commit(0, `{"event":{"type":"item/started","item_type":"user_message","uuid":"canonical"}}`);
    assertThrown(index.commit(2, `{"event":{"type":"item/started","item_type":"user_message","uuid":"side","is_sidechain":true,"native_submission_uuid":"canonical"}}`));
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

@("Claude persisted send identities come from canonical starts and steering")
unittest
{
    ReferenceIndex index = ReferenceIndex("claude");
    size_t seq;
    auto identities(string envelope, bool hasRaw = false)
    {
        string result;
        index.commit(seq++, envelope, hasRaw, &result);
        return result;
    }

    enum start = `{"event":{"type":"item/started","item_type":"user_message","uuid":"start"}}`;
    assert(identities(start, true) == "start");
    assert(identities(start) == null);
    assert(identities(`{"event":{"type":"item/started","item_type":"text","uuid":"reply"}}`,
        true) == null);
    assert(identities(`{"event":{"type":"user_message/consumed","uuid":"queue","native_uuid":"steered","consumed_as":"steering"}}`)
        == "steered");
    assert(identities(`{"event":{"type":"user_message/consumed","uuid":"queue","native_uuid":"cancelled","consumed_as":"cancelled"}}`)
        == null);
    assert(identities(`{"unconfirmedUserEvent":{},"browser_nonce":"receipt","native_uuid":"receipt"}`,
        true) == null);
}

@("Assistant starts open, join and reopen rows in their own scope")
unittest
{
    ReferenceIndex index;
    assert(index.commit(0, `{"event":{"type":"item/started","item_type":"tool_use","item_id":"tool"}}`).base.row == 0);
    assert(index.commit(1, `{"event":{"type":"item/started","item_type":"text","item_id":"child","parent_tool_use_id":"tool"}}`).base.row == 1);
    assert(index.commit(2, `{"event":{"type":"item/started","item_type":"text","item_id":"root"}}`).base.row == 0);
    assert(index.commit(3, `{"event":{"type":"turn/result"}}`).base.row == 0);
    assert(index.commit(4, `{"event":{"type":"turn/result"}}`).base.row == Base.missing);
    assert(index.commit(5, `{"event":{"type":"turn/delta","parent_tool_use_id":"tool"}}`).base.row == 1);
    assert(index.commit(6, `{"event":{"type":"turn/stop","parent_tool_use_id":"tool"}}`).base.row == 1);
    assert(index.commit(7, `{"event":{"type":"turn/stop","parent_tool_use_id":"tool"}}`).base.row == Base.missing);
    assert(index.commit(8, `{"event":{"type":"item/started","item_type":"text","item_id":"child","parent_tool_use_id":"tool"}}`).base.row == 8);
    assert(index.commit(9, `{"event":{"type":"item/started","item_type":"text","item_id":"root"}}`).base.row == 9);
}

@("Repeated starts name the original block and its row across interleaved scopes")
unittest
{
    ReferenceIndex index;
    enum root = `{"event":{"type":"item/started","item_type":"text","item_id":"shared"}}`;
    enum child = `{"event":{"type":"item/started","item_type":"text","item_id":"shared","parent_tool_use_id":"tool"}}`;
    index.commit(0, `{"event":{"type":"item/started","item_type":"tool_use","item_id":"tool"}}`);
    index.commit(1, root);
    index.commit(2, child);
    const rootRepeat = index.commit(3, root).base;
    assert(rootRepeat.primary == 1 && rootRepeat.row == 0);
    enum delta = `{"event":{"type":"item/delta","item_id":"shared"}}`;
    assert(index.commit(4, delta).base.primary == 1);
    const childRepeat = index.commit(5, child).base;
    assert(childRepeat.primary == 2 && childRepeat.row == 2);
    assert(index.commit(6, delta).base.primary == 2);
    index.commit(7, `{"event":{"type":"turn/stop"}}`);
    const reopened = index.commit(8, root).base;
    assert(reopened.primary == Base.absent && reopened.row == 8);
}

@("Abandoning the last block removes the row unless it has an embedded notice")
unittest
{
    foreach (withNotice; [false, true])
    {
        ReferenceIndex index;
        enum start = `{"event":{"type":"item/started","item_type":"text","item_id":"text"}}`;
        assert(index.commit(0, `{"event":{"type":"agent/notice","uuid":"standalone"}}`).base.row == Base.missing);
        assert(index.commit(1, start).base.row == 1);
        size_t seq = 2;
        if (withNotice)
            assert(index.commit(seq++, `{"event":{"type":"agent/notice","uuid":"embedded"}}`).base.row == 1);
        const abandoned = index.commit(seq++, `{"event":{"type":"item/abandoned","item_id":"text"}}`).base;
        assert(abandoned.primary == 1 && abandoned.row == Base.absent);
        assert(index.commit(seq, start).base.row == (withNotice ? 1 : seq));
    }
}

@("Successive steering starts name the same insertion row")
unittest
{
    auto index = ReferenceIndex("claude");
    index.commit(0, `{"event":{"type":"item/started","item_type":"text","item_id":"root"}}`);
    index.commit(1, `{"event":{"type":"item/started","item_type":"text","item_id":"child","parent_tool_use_id":"tool"}}`);
    assert(index.commit(2, `{"event":{"type":"item/started","item_type":"user_message","uuid":"first","is_steering":true}}`).base.row == 0);
    assert(index.commit(3, `{"event":{"type":"item/started","item_type":"user_message","uuid":"nested","parent_tool_use_id":"tool","is_steering":true}}`).base.row == 1);
    assert(index.commit(4, `{"event":{"type":"item/started","item_type":"user_message","uuid":"second","is_steering":true}}`).base.row == 0);
    assert(index.commit(5, `{"event":{"type":"item/started","item_type":"user_message","uuid":"meta","is_meta":true}}`).base.row == Base.absent);
    index.commit(6, `{"event":{"type":"turn/stop"}}`);
    assert(index.commit(7, `{"event":{"type":"item/started","item_type":"user_message","uuid":"next"}}`).base.row == Base.absent);
    import std.algorithm : sort;
    auto users = index.users.values;
    assert(users.length == 5);
    users.sort!((a, b) => a.order.before(b.order));
    assert(users[0].uuid == "first" && users[1].uuid == "second");
    assert(users[0].order.before(DisplayOrder(0)));
    assert(users[1].order.before(DisplayOrder(0)));
    assert(users[2].uuid == "nested" && users[3].uuid == "meta");
    assert(users[4].uuid == "next");
    assert(users[4].order == DisplayOrder(7));
}

@("Replay echoes publish pending state only for a pending predecessor")
unittest
{
    ReferenceIndex index;
    index.commit(0, `{"event":{"type":"item/started","item_type":"user_message","uuid":"pending","pending":true}}`);
    auto replay = index.commit(1, `{"event":{"type":"item/started","item_type":"user_message","uuid":"pending","native_submission_uuid":"pending","is_replay":true}}`).base;
    assert(replay.primary == 0 && replay.echoPending);
    assert(!index.commit(2, `{"event":{"type":"item/started","item_type":"user_message","uuid":"unmatched","native_submission_uuid":"unmatched","is_replay":true}}`).base.echoPending);
    assert(!index.commit(3, `{"event":{"type":"item/started","item_type":"user_message","uuid":"unmatched","native_submission_uuid":"unmatched","is_replay":true}}`).base.echoPending);
    assert(!index.commit(4, `{"event":{"type":"item/started","item_type":"user_message","uuid":"pending","native_submission_uuid":"pending"}}`).base.echoPending);
}

@("Root assistant starts publish ascending confirmations even for duplicate blocks")
unittest
{
    ReferenceIndex index;
    enum start = `{"event":{"type":"item/started","item_type":"text","item_id":"reply"}}`;
    assert(index.commit(0, start).base.confirmed.length == 0);
    index.commit(1, `{"event":{"type":"item/started","item_type":"user_message","uuid":"first","pending":true}}`);
    index.commit(2, `{"event":{"type":"item/started","item_type":"user_message","uuid":"second","pending":true}}`);
    index.commit(3, `{"event":{"type":"item/started","item_type":"user_message","uuid":"second","native_submission_uuid":"second","is_replay":true}}`);
    index.commit(4, `{"event":{"type":"item/started","item_type":"user_message","uuid":"first","native_submission_uuid":"first","is_replay":true}}`);
    assert(index.commit(5, `{"event":{"type":"item/started","item_type":"text","item_id":"nested","parent_tool_use_id":"tool"}}`).base.confirmed.length == 0);
    assert(index.commit(6, `{"event":{"type":"item/started","item_type":"text","item_id":"side","is_sidechain":true}}`).base.confirmed.length == 0);
    auto repeat = index.commit(7, start).base;
    assert(repeat.primary == 0 && repeat.confirmed == [3, 4]);
    assert(index.commit(8, start).base.confirmed.length == 0);
}

@("Malformed JSON envelopes throw Exception and hot-path commits allocate no GC memory")
unittest
{
    import core.memory : GC;
    import std.exception : assertThrown;

    static assert(!__traits(compiles, JsonView("{}")));

    ReferenceIndex index;
    foreach (bad; [
        "{",
        `{"event":123}`,
        `{"event":null}`,
        `{"event":{"type":"item/started","is_meta":"true"}}`,
        `{"event":{"type":"agent/context","owner":123}}`,
        `{"event":{"type":"turn/stop","owner":{"x":1}}}`,
        `{"event":{"type":"turn/retracted","notice":"bad"}}`,
        `{"event":{"type":"item/started","uuid":42}}`,
        `{"event":{"type":"item/started","uuid":nope}}`,
    ])
    {
        assertThrown!Exception(ReferenceIndex.classify(bad), bad);
        assertThrown!Exception(index.commit(0, bad), bad);
    }

    // Duplicate object members merge: later explicit values overwrite, omitted fields remain.
    enum dupEvent = `{"event":{"type":"turn/stop"},"event":{}}`;
    assert(ReferenceIndex.classify(dupEvent).kind == EventKind.turnStop);
    assert(index.commit(0, dupEvent).facts.kind == EventKind.turnStop);
    assert(ReferenceIndex.classify(`{"event":{"type":"turn/stop","type":"turn/result"}}`).kind == EventKind.turnResult);

    {
        ReferenceIndex dupIndex;
        dupIndex.commit(0, `{"event":{"type":"item/started","item_type":"tool_use","item_id":"tool"}}`);
        assert(dupIndex.commit(1, `{"event":{"type":"agent/context","owner":{"kind":"tool","id":"tool"},"owner":{}}}`).base
            == Base(0));
    }
    {
        ReferenceIndex dupIndex;
        dupIndex.commit(0, `{"event":{"type":"agent/notice","uuid":"n1"}}`);
        dupIndex.commit(1, `{"event":{"type":"turn/retracted","notice":{"type":"agent/notice","uuid":"n1"},"notice":{}}}`);
        assert(dupIndex.commit(2, `{"event":{"type":"agent/context","owner":{"kind":"message","id":"n1"}}}`).base
            == Base(1));
    }

    auto userStart = `{"event":{"type":"item/started","item_type":"user_message","uuid":"u1","native_origin":"user"}}`.idup;
    auto sourceBlock = GC.addrOf(userStart.ptr);
    string persistedUuid;
    auto userResult = index.commit(0, userStart, true, &persistedUuid);
    assert(persistedUuid == "u1" && GC.addrOf(persistedUuid.ptr) !is sourceBlock);
    assert(!userResult.nativeOrigin.isNull && userResult.nativeOrigin.get == "user");
    assert(GC.addrOf(userResult.nativeOrigin.get.ptr) !is sourceBlock);

    index.commit(1, `{"event":{"type":"item/started","item_type":"text","item_id":"t1"}}`);
    enum delta = `{"event":{"type":"item/delta","item_id":"t1","delta_type":"text_delta","text":"hello world"}}`;
    enum completed = `{"event":{"type":"item/completed","item_id":"t1","text":"hello world"}}`;
    enum turnDelta = `{"event":{"type":"turn/delta"}}`;

    auto before = GC.stats().allocatedInCurrentThread;
    assert(ReferenceIndex.classify(delta).kind == EventKind.itemDelta);
    assert(index.commit(2, delta).base.primary == 1);
    assert(index.commit(3, completed).base.primary == 1);
    assert(index.commit(4, turnDelta).base.row == 1);
    assert(GC.stats().allocatedInCurrentThread == before);
}
