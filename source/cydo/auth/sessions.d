module cydo.auth.sessions;

version (unittest) import cydo.foundation.testing : TestDir;

import cydo.auth : randomToken, tokenHash;
import cydo.domain.storage.persistence : Durability, Persistence;
import std.datetime : SysTime;
import std.typecons : Nullable;

enum AuthMethod { password, login_link }

enum defaultLifetimeSeconds = 7 * 24 * 60 * 60;
enum touchIntervalSeconds = 60 * 60;
enum maxLifetimeDays = 400;

struct ValidatedSession
{
	string hash;
	int persistent;
}

struct SessionInfo
{
	string id;
	string user_agent;
	string peer_address;
	long created_at;
	long last_seen_at;
	string auth_method;
	int persistent;
	int current;
}

struct SessionStore
{
	alias Clock = SysTime delegate();

	private Persistence* persistence;
	private Clock clock;
	private long delegate() lifetime;

	this(Persistence* persistence, Clock clock, long delegate() lifetime = null)
	{
		this.persistence = persistence;
		this.clock = clock;
		this.lifetime = lifetime is null ? () => cast(long) defaultLifetimeSeconds : lifetime;
	}

	string create(AuthMethod method, string epoch, bool persistent = true,
		string userAgent = "", string peerAddress = "")
	{
		import std.conv : to;

		auto token = randomToken();
		auto now = clock().toUnixTime();
		persistence.db.stmt!("INSERT INTO auth_sessions "
			~ "(id, token_hash, credential_epoch, auth_method, created_at, last_seen_at, persistent, user_agent, peer_address) "
			~ "VALUES (lower(hex(randomblob(16))), ?, COALESCE(?, ''), ?, ?, ?, ?, COALESCE(?, ''), COALESCE(?, ''))")
			.exec(tokenHash(token), epoch, method.to!string, now, now, persistent, userAgent, peerAddress);
		return token;
	}

	/// Return the hash of a live token for the current credential epoch.
	Nullable!ValidatedSession validate(string token, string currentEpoch)
	{
		auto hash = tokenHash(token);
		auto now = clock().toUnixTime();
		foreach (string storedHash, int persistent; persistence.db.stmt!(
			"SELECT token_hash, persistent FROM auth_sessions WHERE token_hash = ? " ~
			"AND credential_epoch = COALESCE(?, '') AND last_seen_at > ?")
			.iterate(hash, currentEpoch, now - lifetime()))
			return Nullable!ValidatedSession(ValidatedSession(storedHash, persistent));
		return Nullable!ValidatedSession.init;
	}

	bool touch(string hash)
	{
		auto now = clock().toUnixTime();
		foreach (string updated; persistence.db.stmt!("UPDATE auth_sessions SET last_seen_at = ? WHERE token_hash = ? " ~
			"AND last_seen_at <= ? AND last_seen_at > ? RETURNING token_hash")
			.iterate(now, hash, now - touchIntervalSeconds, now - lifetime()))
			return true;
		return false;
	}

	string[] revoke(string token)
	{
		string[] hashes;
		foreach (string hash; persistence.db.stmt!(
			"DELETE FROM auth_sessions WHERE token_hash = ? RETURNING token_hash").iterate(tokenHash(token)))
			hashes ~= hash;
		return hashes;
	}

	SessionInfo[] list(string currentEpoch, string currentHash)
	{
		SessionInfo[] result;
		foreach (string id, string userAgent, string peerAddress, long createdAt, long lastSeenAt,
			string authMethod, int persistent, int current; persistence.db.stmt!(
			"SELECT id, user_agent, peer_address, created_at, last_seen_at, auth_method, persistent, token_hash = ? "
			~ "FROM auth_sessions WHERE credential_epoch = COALESCE(?, '') AND last_seen_at > ? "
			~ "ORDER BY token_hash = ? DESC, last_seen_at DESC, id")
			.iterate(currentHash, currentEpoch, clock().toUnixTime() - lifetime(), currentHash))
			result ~= SessionInfo(id, userAgent, peerAddress, createdAt, lastSeenAt, authMethod, persistent, current);
		return result;
	}

	string[] revokeById(string id, string currentHash)
	{
		string[] hashes;
		foreach (string hash; persistence.db.stmt!(
			"DELETE FROM auth_sessions WHERE id = ? AND token_hash != ? RETURNING token_hash")
			.iterate(id, currentHash))
			hashes ~= hash;
		return hashes;
	}

	string[] revokeAll()
	{
		string[] hashes;
		foreach (string hash; persistence.db.stmt!"DELETE FROM auth_sessions RETURNING token_hash".iterate())
			hashes ~= hash;
		return hashes;
	}

	string[] revokeOtherEpochs(string epoch)
	{
		string[] hashes;
		foreach (string hash; persistence.db.stmt!(
			"DELETE FROM auth_sessions WHERE credential_epoch != COALESCE(?, '') RETURNING token_hash").iterate(epoch))
			hashes ~= hash;
		return hashes;
	}

	string[] sweep()
	{
		auto now = clock().toUnixTime();
		string[] hashes;
		foreach (string hash; persistence.db.stmt!(
			"DELETE FROM auth_sessions WHERE last_seen_at <= ? RETURNING token_hash")
			.iterate(now - lifetime()))
			hashes ~= hash;
		return hashes;
	}
}

unittest // The persisted session uses the SHA-256 digest and survives reopening.
{
	import std.algorithm : all;
	import std.digest : LetterCase, toHexString;
	import std.digest.sha : sha256Of;
	import std.file : remove, tempDir;
	import std.path : buildPath;
	import std.uuid : randomUUID;

	auto scratch = TestDir("auth");
	auto path = buildPath(scratch.path, "sessions.sqlite");
	auto now = SysTime.fromUnixTime(1_700_000_000);
	string token;
	string hash;
	{
		auto persistence = Persistence(path, Durability.fast);
		auto store = SessionStore(&persistence, () => now);
		token = store.create(AuthMethod.password, "a");
		assert(token.length == 43);
		assert(token.all!(c => (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z')
			|| (c >= '0' && c <= '9') || c == '-' || c == '_'));
		hash = toHexString!(LetterCase.lower)(sha256Of(token)).idup;
		string[] storedHashes;
		foreach (string storedHash; persistence.db.stmt!"SELECT token_hash FROM auth_sessions".iterate())
			storedHashes ~= storedHash;
		assert(storedHashes == [hash]);
	}

	auto reopened = Persistence(path, Durability.fast);
	auto store = SessionStore(&reopened, () => now);
	assert(store.validate(token, "a").get.hash == hash);
}

unittest // Epoch validation applies even before stale rows have been revoked.
{
	auto now = SysTime.fromUnixTime(1_700_000_000);
	auto persistence = Persistence(":memory:", Durability.fast);
	auto store = SessionStore(&persistence, () => now);
	auto token = store.create(AuthMethod.password, "a");
	assert(!store.validate(token, "a").isNull);
	assert(store.validate(token, "b").isNull);
}

unittest // Touch extends idle expiry and is throttled to once an hour.
{
	import core.time : days, hours, seconds;

	auto created = SysTime.fromUnixTime(1_700_000_000);
	auto now = created;
	auto persistence = Persistence(":memory:", Durability.fast);
	auto store = SessionStore(&persistence, () => now);
	auto touched = store.create(AuthMethod.password, "a");
	auto untouched = store.create(AuthMethod.password, "a");
	auto hash = store.validate(touched, "a").get.hash;

	now = created + 6.days + 23.hours;
	assert(store.validate(touched, "a").get.hash == hash);
	store.touch(hash);
	now += 1.hours;
	assert(store.validate(untouched, "a").isNull);
	assert(store.validate(touched, "a").get.hash == hash);
	store.touch(hash);
	auto lastTouch = now;

	now += 1.hours - 1.seconds;
	store.touch(hash);
	now = lastTouch + 7.days - 1.seconds;
	assert(store.validate(touched, "a").get.hash == hash);
	now += 1.seconds;
	assert(store.validate(touched, "a").isNull);
}

unittest // Active sessions can outlive 30 days and sweeping uses the live lifetime.
{
	import core.time : days;

	auto created = SysTime.fromUnixTime(1_700_000_000);
	auto now = created;
	long lifetime = defaultLifetimeSeconds;
	auto persistence = Persistence(":memory:", Durability.fast);
	auto store = SessionStore(&persistence, () => now, () => lifetime);
	auto active = store.create(AuthMethod.password, "a");
	auto hash = store.validate(active, "a").get.hash;
	foreach (day; [6, 12, 18, 24, 30])
	{
		now = created + day.days;
		store.touch(hash);
	}
	now += 2.days;
	assert(store.validate(active, "a").get.hash == hash);
	assert(store.sweep().length == 0);

	lifetime = 2.days.total!"seconds";
	assert(store.validate(active, "a").isNull);
	assert(store.sweep() == [hash]);
	assert(store.sweep().length == 0);
}

unittest // Revocation reports the hashes it removed and leaves other sessions usable.
{
	import std.algorithm : sort;

	auto now = SysTime.fromUnixTime(1_700_000_000);
	auto persistence = Persistence(":memory:", Durability.fast);
	auto store = SessionStore(&persistence, () => now);
	auto single = store.create(AuthMethod.password, "a");
	auto old = store.create(AuthMethod.password, "a");
	auto current = store.create(AuthMethod.password, "b");
	auto link = store.create(AuthMethod.login_link, "b");
	auto singleHash = store.validate(single, "a").get.hash;
	auto oldHash = store.validate(old, "a").get.hash;
	auto currentHash = store.validate(current, "b").get.hash;
	auto linkHash = store.validate(link, "b").get.hash;

	assert(store.revoke(single) == [singleHash]);
	assert(store.validate(single, "a").isNull);
	assert(store.revoke(single).length == 0);
	assert(store.validate(old, "a").get.hash == oldHash);

	assert(store.revokeOtherEpochs("b") == [oldHash]);
	assert(store.validate(old, "a").isNull);
	assert(store.validate(current, "b").get.hash == currentHash);
	assert(store.validate(link, "b").get.hash == linkHash);

	assert(store.revokeAll().sort().release == [currentHash, linkHash].sort().release);
	assert(store.validate(current, "b").isNull);
	assert(store.validate(link, "b").isNull);
	assert(store.revokeAll().length == 0);
}

unittest // The list includes only live sessions from the current epoch and identifies this device.
{
	import core.time : days, hours;

	auto now = SysTime.fromUnixTime(1_700_000_000);
	auto persistence = Persistence(":memory:", Durability.fast);
	auto store = SessionStore(&persistence, () => now);
	store.create(AuthMethod.password, "current");
	now += 7.days;
	store.create(AuthMethod.password, "old");
	auto current = store.create(AuthMethod.password, "current", false, "Browser A", "192.0.2.1");
	auto currentHash = store.validate(current, "current").get.hash;
	auto created = now.toUnixTime();
	now += 2.hours;
	assert(store.touch(currentHash));
	auto other = store.create(AuthMethod.login_link, "current", true, "Browser B", "192.0.2.2");
	auto otherHash = store.validate(other, "current").get.hash;
	auto seen = now.toUnixTime();

	auto sessions = store.list("current", currentHash);
	assert(sessions.length == 2);
	auto currentId = sessions[0].id;
	auto otherId = sessions[1].id;
	assert(currentId.length && otherId.length && currentId != otherId);
	foreach (id; [currentId, otherId])
		assert(id != currentHash && id != otherHash && id != current && id != other);
	assert(sessions[0] == SessionInfo(currentId, "Browser A", "192.0.2.1", created, seen, "password", 0, 1));
	assert(sessions[1] == SessionInfo(otherId, "Browser B", "192.0.2.2", seen, seen, "login_link", 1, 0));
}
