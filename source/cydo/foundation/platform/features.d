module cydo.foundation.platform.features;

import std.typecons : Nullable;

enum Feature
{
	isolateFilesystem,
	isolateProcesses,
	isolateEnvironment,
	sandboxPaths,
	sandboxGitIdentity,
	limits,
	worktreeDedup,
	terminal,
	bash,
	unsandboxedCommand,
	heicJail,
	nixClosures,
	publicUnixListener,
	claude,
	codex,
	copilot,
	pi,
	agy,
	opencode,
}

private struct FeatureSupport
{
	string name;
	bool windows;
	string driver;
}

private immutable FeatureSupport[Feature] support = [
	Feature.isolateFilesystem: FeatureSupport("bwrap filesystem isolation (including the Git overlay)"),
	Feature.isolateProcesses: FeatureSupport("bwrap process isolation"),
	Feature.isolateEnvironment: FeatureSupport("environment isolation"),
	Feature.sandboxPaths: FeatureSupport("sandbox path mount modes"),
	Feature.sandboxGitIdentity: FeatureSupport("sandbox Git identity"),
	Feature.limits: FeatureSupport("systemd resource limits"),
	Feature.worktreeDedup: FeatureSupport("btrfs worktree deduplication"),
	Feature.terminal: FeatureSupport("PTY terminal"),
	Feature.bash: FeatureSupport("CyDo Bash tool"),
	Feature.unsandboxedCommand: FeatureSupport("unsandboxed command execution"),
	Feature.heicJail: FeatureSupport("HEIC helper jail"),
	Feature.nixClosures: FeatureSupport("Nix-closure disk usage"),
	Feature.publicUnixListener: FeatureSupport("public Unix web listener"),
	Feature.claude: FeatureSupport("Claude agent driver", false, "claude"),
	Feature.codex: FeatureSupport("Codex agent driver", true, "codex"),
	Feature.copilot: FeatureSupport("Copilot agent driver", false, "copilot"),
	Feature.pi: FeatureSupport("Pi agent driver", false, "pi"),
	Feature.agy: FeatureSupport("Antigravity agent driver", false, "agy"),
	Feature.opencode: FeatureSupport("OpenCode agent driver", false, "opencode"),
];

enum Platform { linux, windows }

version (Windows)
	enum currentPlatform = Platform.windows;
else
	enum currentPlatform = Platform.linux;

bool supportsFeature(Feature feature, Platform platform = currentPlatform) pure
{
	return platform == Platform.linux || support[feature].windows;
}

Nullable!Feature registeredDriverFeature(string name) pure
{
	if (name.length)
		foreach (feature, entry; support)
			if (entry.driver == name)
				return Nullable!Feature(feature);
	return Nullable!Feature.init;
}

void requireDriverSupport(string name, lazy string source, Platform platform = currentPlatform) pure
{
	auto feature = registeredDriverFeature(name);
	if (!feature.isNull)
		requireFeature(feature.get, source, platform);
}

string unsupportedFeatureReason(Feature feature, lazy string source, Platform platform = currentPlatform) pure
{
	return supportsFeature(feature, platform) ? null
		: source ~ ": " ~ support[feature].name ~ " is unsupported on Windows";
}

void requireFeature(Feature feature, lazy string source, Platform platform = currentPlatform) pure
{
	if (auto reason = unsupportedFeatureReason(feature, source, platform))
		throw new Exception(reason);
}
