module sqlite_smoke;

import std.exception : enforce;

import ae.sys.sqlite3 : SQLite;

void smokeSQLite()
{
	auto db = new SQLite(":memory:");
	scope(exit) db.close();

	auto statement = db.prepare("SELECT 42");
	scope(exit) destroy(statement);

	enforce(statement.step(), "SQLite smoke query returned no row");
	enforce(statement.column!int(0) == 42, "SQLite smoke query returned the wrong value");
}
