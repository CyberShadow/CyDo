module cydo.foundation.platform.features_test;

version (unittest):

import cydo.foundation.platform.features : Feature, Platform, requireFeature, supportsFeature;

unittest
{
	import std.traits : EnumMembers;

	foreach (feature; EnumMembers!Feature)
	{
		assert(supportsFeature(feature, Platform.linux), "Linux support missing for " ~ feature.stringof);
		requireFeature(feature, feature.stringof, Platform.linux);
	}
}

unittest
{
	assert(supportsFeature(Feature.codex, Platform.windows));
	requireFeature(Feature.codex, "codex", Platform.windows);
}

unittest
{
	import std.exception : collectException;
	import std.traits : EnumMembers;
	import std.typecons : tuple;

	immutable cases = [
		Feature.isolateFilesystem: tuple("sandbox.isolate_filesystem", "bwrap filesystem isolation (including the Git overlay)"),
		Feature.isolateProcesses: tuple("sandbox.isolate_processes", "bwrap process isolation"),
		Feature.isolateEnvironment: tuple("sandbox.isolate_environment", "environment isolation"),
		Feature.sandboxPaths: tuple("sandbox.paths", "sandbox path mount modes"),
		Feature.sandboxGitIdentity: tuple("sandbox.git", "sandbox Git identity"),
		Feature.limits: tuple("limits", "systemd resource limits"),
		Feature.worktreeDedup: tuple("worktree deduplication", "btrfs worktree deduplication"),
		Feature.terminal: tuple("terminal", "PTY terminal"),
		Feature.bash: tuple("Bash", "CyDo Bash tool"),
		Feature.unsandboxedCommand: tuple("unsandboxed_command_execution", "unsandboxed command execution"),
		Feature.heicJail: tuple("HEIC helper", "HEIC helper jail"),
		Feature.nixClosures: tuple("nix_roots", "Nix-closure disk usage"),
		Feature.publicUnixListener: tuple("CYDO_LISTEN_SOCKET", "public Unix web listener"),
		Feature.claude: tuple("claude", "Claude agent driver"),
		Feature.copilot: tuple("copilot", "Copilot agent driver"),
		Feature.pi: tuple("pi", "Pi agent driver"),
		Feature.agy: tuple("agy", "Antigravity agent driver"),
		Feature.opencode: tuple("opencode", "OpenCode agent driver"),
	];
	assert(cases.length == EnumMembers!Feature.length - 1);

	foreach (feature, diagnostic; cases)
	{
		const source = diagnostic[0];
		const name = diagnostic[1];
		assert(!supportsFeature(feature, Platform.windows), "Unexpected Windows support for " ~ source);
		auto error = collectException(requireFeature(feature, source, Platform.windows));
		assert(error !is null, "Missing Windows rejection for " ~ source);
		assert(error.msg == source ~ ": " ~ name ~ " is unsupported on Windows", error.msg);
	}
}
