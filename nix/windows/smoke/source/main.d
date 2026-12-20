module main;

import std.stdio : writeln;

import socket_smoke : smokeSocket;
import sqlite_smoke : smokeSQLite;

void main()
{
	smokeSocket();
	smokeSQLite();
	writeln("Windows toolchain smoke passed");
}
