module cydo.workflow.usage.service;

version (unittest) import cydo.runtime.launch.types : testLaunch;
version (unittest) import cydo.foundation.platform.process : ProcessSpec;
import core.time : Duration, MonoTime, msecs, seconds;
import std.exception : enforce;
import std.logger : errorf, tracef;
import std.typecons : Nullable;

import cydo.domain.usage.plan_usage : PlanUsageReport, PlanUsageSource, PlanUsageSourceClosed;
import cydo.domain.usage.tracker : AgentUsageTracker, EffectiveUsageRow, PlanUsageObservation;
import cydo.protocol : translatedEventHead;
import cydo.runtime.config : AgentDriver, CydoConfig, UsagePollingPeriod, defaultUsagePollingPeriod, driverSupportsPlanUsage;

private struct RefreshSchedule
{
	string agentName;
	AgentDriver driver;
	bool inFlight;
	uint turnsSinceRefresh;
	// When set, this tid is registered in sessions_ for this schedule's agent.
	Nullable!int turnSourceTid;
	MonoTime lastRefreshSentAt;
	Duration armedPeriod;
	void delegate() cancelTimer;

	bool turnRefreshDue(UsagePollingPeriod period) const pure
	{
		return !inFlight && period.turns.set && turnsSinceRefresh >= period.turns.value;
	}

	void turnCompleted(int tid) pure
	{
		turnsSinceRefresh++;
		turnSourceTid = tid;
	}

	void sessionClosed(int tid) pure
	{
		if (!turnSourceTid.isNull && turnSourceTid.get == tid)
			turnSourceTid.nullify();
	}

	void sent(MonoTime sentAt) pure
	{
		assert(!inFlight);
		inFlight = true;
		turnsSinceRefresh = 0;
		turnSourceTid.nullify();
		lastRefreshSentAt = sentAt;
	}
}

class PlanUsageService
{
	private struct Registration
	{
		PlanUsageSource source;
		string agentName;
		MonoTime registeredAt;
		bool pollable;
	}

	private Registration[int] sessions_;
	private RefreshSchedule*[string] schedules_;
	private UsagePollingPeriod[string] periods_;
	private void delegate() delegate(MonoTime, void delegate()) arm_;
	private MonoTime delegate() now_;
	private long delegate() nowUnix_;
	private void delegate() cancelRollover_;
	private Nullable!long rolloverDeadline_;
	private AgentUsageTracker tracker_;
	private void delegate(string) broadcast_;
	private void delegate(string, PlanUsageReport, long) recordPlanReport_;

	this(void delegate(string) broadcast, void delegate() delegate(MonoTime, void delegate()) arm,
		MonoTime delegate() now, long delegate() nowUnix,
		void delegate(string, PlanUsageReport, long) recordPlanReport, string delegate(string) accountLabel)
	{
		tracker_ = new AgentUsageTracker(accountLabel);
		broadcast_ = broadcast;
		arm_ = arm;
		now_ = now;
		nowUnix_ = nowUnix;
		recordPlanReport_ = recordPlanReport;
	}

	void delegate(int) catalogChanged;

	void sessionStarted(int tid, PlanUsageSource source, string agentName, AgentDriver driver)
	{
		auto previous = agentForSession(tid);
		if (previous.length > 0 && previous != agentName)
			sessionEnded(tid);

		auto reason = source.planUsageUnsupportedReason;
		sessions_[tid] = Registration(source, agentName, now_(), reason is null);
		if (catalogChanged)
			catalogChanged(tid);
		if (agentName !in schedules_)
			schedules_[agentName] = new RefreshSchedule(agentName, driver);
		auto schedule = schedules_[agentName];
		if (reason !is null)
		{
			auto nowUnix = nowUnix_();
			publishObservation(tracker_.recordUnavailable(agentName, reason, nowUnix), nowUnix);
			return;
		}
		auto period = periodForAgent(schedule.agentName, schedule.driver);
		if (source.planUsageAvailable && !period.disabled && !schedule.inFlight)
			send(agentName, schedule, source, period);
		else
			updateTimer(agentName, schedule, period);
	}

	void sessionEnded(int tid)
	{
		auto registration = tid in sessions_;
		if (registration is null)
			return;
		auto agentName = registration.agentName;
		auto schedule = schedules_[agentName];
		schedule.sessionClosed(tid);
		sessions_.remove(tid);
		if (catalogChanged)
			catalogChanged(tid);

		foreach (ref session; sessions_)
		{
			if (session.agentName != agentName)
				continue;
			updateTimer(agentName, schedule, periodForAgent(schedule.agentName, schedule.driver));
			return;
		}
		cancelTimer(schedule);
		schedules_.remove(agentName);
	}

	private string agentForSession(int tid)
	{
		return sessions_.get(tid, Registration.init).agentName;
	}

	void observeEvent(int tid, string translated)
	{
		auto registration = tid in sessions_;
		if (registration is null || !registration.pollable)
			return;

		auto event = translatedEventHead(translated);
		enforce(event.type !is null, "Usage event requires a type");
		if (event.type != "turn/result")
			return;

		reconcileRollover(nowUnix_());
		auto schedule = schedules_[registration.agentName];
		auto period = periodForAgent(schedule.agentName, schedule.driver);
		if (period.disabled)
			return;
		schedule.turnCompleted(tid);
		sendDueTurnRefresh(registration.agentName, schedule, period);
	}

	void observeReport(int tid, PlanUsageReport report)
	{
		auto registration = tid in sessions_;
		if (registration is null)
			return;
		string payload;
		auto nowUnix = nowUnix_();
		auto receivedAt = now_();
		recordPlanReport_(registration.agentName, report, nowUnix);
		tracker_.applyReport(registration.agentName, report, receivedAt, nowUnix, payload, PlanUsageObservation.push);
		publishObservation(payload, nowUnix);
	}

	void observeRejection(int tid, string reason)
	{
		auto registration = tid in sessions_;
		if (registration is null)
			return;
		auto nowUnix = nowUnix_();
		publishObservation(tracker_.recordError(registration.agentName, reason, PlanUsageObservation.push, nowUnix),
			nowUnix);
	}

	void configChanged(const ref CydoConfig config)
	{
		UsagePollingPeriod[string] periods;
		foreach (name, ref agent; config.agents)
			if (driverSupportsPlanUsage(agent.driver.value))
				periods[name] = agent.effectiveUsagePollingPeriod(agent.driver.value);
		periods_ = periods;

		foreach (payload; tracker_.accountLabelChanges(nowUnix_()))
			broadcast_(payload);

		foreach (agentName, schedule; schedules_)
			updateTimer(agentName, schedule, periodForAgent(schedule.agentName, schedule.driver));
	}

	private UsagePollingPeriod periodForAgent(string agentName, AgentDriver driver)
	{
		if (auto period = agentName in periods_)
			return *period;
		return defaultUsagePollingPeriod(driver).get;
	}

	private static void cancelTimer(RefreshSchedule* schedule)
	{
		if (schedule.cancelTimer !is null)
		{
			schedule.cancelTimer();
			schedule.cancelTimer = null;
		}
	}

	private static bool usable(ref Registration session)
	{
		return session.pollable && session.source.planUsageAvailable;
	}

	private PlanUsageSource latestAliveSource(string agentName)
	{
		Registration* latest;
		foreach (ref session; sessions_)
			if (session.agentName == agentName && usable(session)
				&& (latest is null || session.registeredAt >= latest.registeredAt))
				latest = &session;
		return latest is null ? null : latest.source;
	}

	private PlanUsageSource turnRefreshSource(string agentName, RefreshSchedule* schedule)
	{
		if (!schedule.turnSourceTid.isNull)
		{
			auto registration = &sessions_[schedule.turnSourceTid.get];
			assert(registration.agentName == agentName);
			if (usable(*registration))
				return registration.source;
		}
		return latestAliveSource(agentName);
	}

	private void sendDueTurnRefresh(string agentName, RefreshSchedule* schedule, UsagePollingPeriod period)
	{
		if (schedule.turnRefreshDue(period))
			if (auto source = turnRefreshSource(agentName, schedule))
				send(agentName, schedule, source, period);
	}

	private void updateTimer(string agentName, RefreshSchedule* schedule, UsagePollingPeriod period)
	{
		import std.algorithm : any;

		if (!period.timespan.set || !sessions_.byValue.any!(
			session => session.agentName == agentName && session.pollable))
		{
			cancelTimer(schedule);
			return;
		}
		auto timespan = period.timespan.value;
		if (schedule.cancelTimer !is null && schedule.armedPeriod == timespan)
			return;

		import std.algorithm : max;
		auto delay = schedule.lastRefreshSentAt == MonoTime.init ? timespan
			: max(Duration.zero, schedule.lastRefreshSentAt + timespan - now_());
		armTimer(agentName, schedule, timespan, delay);
	}

	private void armTimer(string agentName, RefreshSchedule* schedule, Duration timespan, Duration delay)
	{
		cancelTimer(schedule);
		schedule.armedPeriod = timespan;
		schedule.cancelTimer = arm_(now_() + delay, {
			schedule.cancelTimer = null;
			// Process reaping can precede the exit callback when stdout remains open.
			auto source = latestAliveSource(agentName);
			auto currentPeriod = periodForAgent(schedule.agentName, schedule.driver);
			if (source is null || schedule.inFlight)
			{
				auto interval = currentPeriod.timespan.value;
				armTimer(agentName, schedule, interval, interval);
				return;
			}
			send(agentName, schedule, source, currentPeriod);
		});
	}

	private void send(string agentName, RefreshSchedule* schedule, PlanUsageSource source, UsagePollingPeriod period)
	{
		auto sentAt = now_();
		auto sentUnix = nowUnix_();
		schedule.sent(sentAt);
		if (period.timespan.set)
			armTimer(agentName, schedule, period.timespan.value, period.timespan.value);
		else
			cancelTimer(schedule);

		source.requestPlanUsage().then((PlanUsageReport report) {
			string payload;
			auto nowUnix = nowUnix_();
			if (schedules_.get(agentName, null) is schedule)
			{
				recordPlanReport_(agentName, report, sentUnix);
				tracker_.applyReport(agentName, report, sentAt, nowUnix, payload);
			}
			publishObservation(payload, nowUnix);
			finishRefresh(agentName, schedule);
		}).except((Exception e) {
			string payload;
			auto nowUnix = nowUnix_();
			if (cast(PlanUsageSourceClosed) e !is null)
				tracef("Plan usage refresh for %s: %s", agentName, e.msg);
			else
			{
				errorf("Plan usage refresh for %s: %s", agentName, e.msg);
				if (schedules_.get(agentName, null) is schedule)
					payload = tracker_.recordError(agentName, e.msg, PlanUsageObservation.poll, nowUnix);
			}
			publishObservation(payload, nowUnix);
			finishRefresh(agentName, schedule);
		}).ignoreResult();
	}

	private void finishRefresh(string agentName, RefreshSchedule* schedule)
	{
		if (schedules_.get(agentName, null) !is schedule)
			return;
		schedule.inFlight = false;
		auto period = periodForAgent(schedule.agentName, schedule.driver);
		sendDueTurnRefresh(agentName, schedule, period);
	}

	private void publishObservation(string payload, long nowUnix)
	{
		if (payload !is null)
			broadcast_(payload);
		reconcileRollover(nowUnix);
	}

	private void reconcileRollover(long nowUnix)
	{
		if (cancelRollover_ !is null)
		{
			cancelRollover_();
			cancelRollover_ = null;
		}

		if (!rolloverDeadline_.isNull && rolloverDeadline_.get <= nowUnix)
			foreach (payload; tracker_.rolloverMessages(rolloverDeadline_.get, nowUnix))
				broadcast_(payload);

		rolloverDeadline_ = tracker_.nextRollover(nowUnix);
		if (rolloverDeadline_.isNull)
			return;

		// epoll_wait cannot express a finite timeout above int.max milliseconds.
		// Recheck long wall-clock waits at that horizon, leaving the Unix reset intact.
		const now = now_();
		const maxWaitTicks = cast(ulong) (MonoTime.zero + int.max.msecs).ticks;
		const room = cast(ulong) (long.max - 1) - cast(ulong) now.ticks;
		assert(now.ticks < long.max - 1, "The monotonic clock has no representable future timer");
		const limit = room < maxWaitTicks ? room : maxWaitTicks;
		const remaining = cast(ulong) rolloverDeadline_.get - cast(ulong) nowUnix;
		const frequency = cast(ulong) MonoTime.ticksPerSecond;
		const ticks = remaining > limit / frequency ? limit : remaining * frequency;
		const when = MonoTime(cast(long) (cast(ulong) now.ticks + ticks));
		cancelRollover_ = arm_(when, {
			cancelRollover_ = null;
			reconcileRollover(nowUnix_());
		});
	}

	EffectiveUsageRow[] rowsFor(string agentName, long nowUnix)
	{
		return tracker_.rowsFor(agentName, nowUnix);
	}

	string[] snapshotMessages()
	{
		auto nowUnix = nowUnix_();
		reconcileRollover(nowUnix);
		return tracker_.snapshotMessages(nowUnix);
	}
}

version (unittest)
{
	import ae.utils.promise : Promise;
	import cydo.foundation.json : jsonParse;
	import cydo.domain.usage.claude_usage : toPlanUsageReport;
	import cydo.foundation.testing : drainNextTicks;
	import cydo.protocol : RateLimitInfo;

	private auto wireRow(string payload, string id)
	{
		import std.algorithm : find;
		import std.json : parseJSON;
		return parseJSON(payload)["rows"].array.find!(window => window["id"].str == id)[0];
	}

	private final class TestUsageSource : PlanUsageSource
	{
		bool running = true;
		bool frozen;
		uint requests;
		Promise!PlanUsageReport pending;

		@property bool planUsageAvailable() { return running && !frozen; }
		string unsupportedReason;
		@property string planUsageUnsupportedReason() { return unsupportedReason; }
		@property void onPlanUsage(void delegate(PlanUsageReport) callback) {}
		@property void onPlanUsageRejected(void delegate(string) callback) {}

		Promise!PlanUsageReport requestPlanUsage()
		{
			requests++;
			pending = new Promise!PlanUsageReport;
			return pending;
		}

		void settle(string window = "five_hour")
		{
			RateLimitInfo info;
			info.rateLimitType = window;
			info.utilization = 0.25;
			pending.fulfill(toPlanUsageReport(info));
			drainNextTicks();
		}
	}

	private final class UsageTestFixture
	{
		PlanUsageService service;
		Duration delay;
		MonoTime deadline;
		MonoTime now = MonoTime(1);
		long nowUnix = 100;
		void delegate() timer;
		uint arms;
		uint cancels;
		string[] broadcasts;

		struct RecordedReport
		{
			string agent;
			PlanUsageReport report;
			long observedAt;
		}

		RecordedReport[] reports;

		this(bool disablePolling = true)
		{
			service = new PlanUsageService((string payload) {
				broadcasts ~= payload;
			}, &arm, () => now, () => nowUnix, (string agent, PlanUsageReport report, long observedAt) {
				reports ~= RecordedReport(agent, report, observedAt);
			}, name => name == "personal" ? "shared" : name);
			if (disablePolling)
				configure("{claude: {usage_polling_period: never}, "
					~ "personal: {driver: claude, usage_polling_period: never}}");
		}

		private void delegate() arm(MonoTime when, void delegate() callback)
		{
			assert(timer is null);
			assert(when >= now);
			deadline = when;
			delay = when - now;
			timer = callback;
			arms++;
			return {
				assert(timer is callback);
				cancels++;
				timer = null;
			};
		}

		void fire()
		{
			auto callback = timer;
			assert(callback !is null);
			timer = null;
			nowUnix += (deadline - now).total!"seconds";
			now = deadline;
			callback();
		}

		void configure(string agents)
		{
			import cydo.runtime.config.yaml : parseYamlConfigString;
			auto config = parseYamlConfigString!CydoConfig("workspaces: {}\nagents: " ~ agents, "config.yaml");
			service.configChanged(config);
		}
	}
}

@("plan usage polls record the send time")
unittest
{
	auto fixture = new UsageTestFixture;
	fixture.configure("{personal: {driver: claude, usage_polling_period: {turns: 1}}}");
	auto source = new TestUsageSource;
	fixture.service.sessionStarted(1, source, "personal", AgentDriver.claude);
	const sentAt = fixture.nowUnix;
	assert(source.requests == 1 && fixture.reports.length == 0);

	fixture.nowUnix += 10;
	source.settle();
	assert(fixture.reports.length == 1);
	auto record = fixture.reports[0];
	assert(record.agent == "personal" && record.observedAt == sentAt);
	assert(record.report.rows.length == 1 && record.report.rows[0].id == "five_hour");
	assert(record.report.rows[0].measure.utilization.get == 25);
}

@("a poll from a replaced schedule leaves no plan usage history")
unittest
{
	auto fixture = new UsageTestFixture;
	fixture.configure("{claude: {usage_polling_period: {turns: 1}}}");
	auto oldSource = new TestUsageSource;
	fixture.service.sessionStarted(1, oldSource, "claude", AgentDriver.claude);
	assert(oldSource.requests == 1);
	fixture.service.sessionEnded(1);

	auto newSource = new TestUsageSource;
	fixture.service.sessionStarted(2, newSource, "claude", AgentDriver.claude);
	assert(newSource.requests == 1);
	oldSource.settle();
	assert(fixture.reports.length == 0);
	newSource.settle("seven_day");
	assert(fixture.reports.length == 1 && fixture.reports[0].report.rows[0].id == "seven_day");
}

@("registered plan usage pushes record the receipt time")
unittest
{
	auto fixture = new UsageTestFixture;
	auto report = toPlanUsageReport(jsonParse!RateLimitInfo(
		`{"rateLimitType":"five_hour","utilization":0.42}`));
	fixture.service.observeReport(1, report);
	assert(fixture.reports.length == 0);

	fixture.service.sessionStarted(1, new TestUsageSource, "personal", AgentDriver.claude);
	fixture.nowUnix += 20;
	fixture.service.observeReport(1, report);
	assert(fixture.reports.length == 1);
	auto record = fixture.reports[0];
	assert(record.agent == "personal" && record.observedAt == fixture.nowUnix);
	assert(record.report.rows == report.rows && record.report.complete == report.complete);
}

unittest
{
	auto fixture = new UsageTestFixture;
	auto source = new TestUsageSource;
	int[] marks;
	fixture.service.catalogChanged = (int tid) { marks ~= tid; };
	fixture.service.sessionStarted(1, source, "claude", AgentDriver.claude);
	assert(marks == [1]);
	assert(source.requests == 0);
	assert(fixture.arms == 0);
	fixture.service.observeReport(1, toPlanUsageReport(jsonParse!RateLimitInfo(
		`{"rateLimitType":"five_hour","utilization":0.42}`)));
	assert(fixture.broadcasts.length == 1);
	assert(source.requests == 0);

	fixture.configure("{claude: {usage_polling_period: {timespan: {seconds: 2}}}}");
	assert(fixture.arms == 1);
	assert(source.requests == 0);
	fixture.fire();
	assert(source.requests == 1);
	assert(fixture.arms == 2);
	fixture.configure("{claude: {usage_polling_period: never}}");
	assert(fixture.timer is null);
	assert(fixture.cancels == 1);
	fixture.service.sessionEnded(1);
	assert(marks == [1, 1]);
	auto snapshot = fixture.service.snapshotMessages();
	source.settle("seven_day");
	assert(fixture.broadcasts.length == 1);
	assert(fixture.service.snapshotMessages() == snapshot);
}

unittest // Each configured agent has independent refresh periods and usage rows.
{
	import std.json : parseJSON;

	auto fixture = new UsageTestFixture;
	fixture.configure("{claude: {usage_polling_period: {turns: 3, timespan: {seconds: 5}}}, "
		~ "custom: {driver: claude, usage_polling_period: {turns: 2}}}");
	auto first = new TestUsageSource;
	auto second = new TestUsageSource;
	fixture.service.sessionStarted(1, first, "claude", AgentDriver.claude);
	fixture.service.sessionStarted(2, second, "custom", AgentDriver.claude);
	assert(first.requests == 1 && second.requests == 1);
	assert(fixture.arms == 1 && fixture.delay == 5.seconds);

	first.settle();
	second.settle("seven_day");
	assert(fixture.broadcasts.length == 2);
	assert(parseJSON(fixture.broadcasts[0])["agent"].str == "claude");
	assert(parseJSON(fixture.broadcasts[1])["agent"].str == "custom");
	auto firstRows = fixture.service.rowsFor("claude", fixture.nowUnix);
	auto secondRows = fixture.service.rowsFor("custom", fixture.nowUnix);
	assert(firstRows.length == 1 && firstRows[0].row.id == "five_hour");
	assert(secondRows.length == 1 && secondRows[0].row.id == "seven_day");

	enum turn = `{"type":"turn/result"}`;
	fixture.service.observeEvent(1, turn);
	fixture.service.observeEvent(1, turn);
	assert(first.requests == 1 && second.requests == 1);
	fixture.service.observeEvent(1, turn);
	assert(first.requests == 2 && second.requests == 1);
	first.settle("seven_day");
	assert(fixture.service.rowsFor("custom", fixture.nowUnix) == secondRows);

	fixture.service.observeEvent(2, turn);
	assert(second.requests == 1);
	fixture.service.observeEvent(2, turn);
	assert(first.requests == 2 && second.requests == 2);
}

@("Plan-usage polling skips the newest Codex source while frozen")
unittest
{
	import core.time : seconds;

	auto fixture = new UsageTestFixture;
	fixture.configure("{codex: {driver: codex, usage_polling_period: {timespan: {seconds: 5}}}}");
	auto older = new TestUsageSource;
	auto newer = new TestUsageSource;
	fixture.service.sessionStarted(1, older, "codex", AgentDriver.codex);
	fixture.now += 1.seconds;
	fixture.service.sessionStarted(2, newer, "codex", AgentDriver.codex);
	older.settle();

	newer.frozen = true;
	fixture.fire();
	assert(older.requests == 2 && newer.requests == 0);
	older.settle();

	newer.frozen = false;
	fixture.fire();
	assert(older.requests == 2 && newer.requests == 1);
	newer.settle();
}

version (linux)
@("Antigravity usage polling skips a frozen worker and selects it again after thaw")
unittest
{
	import ae.net.asockets : socketManager;
	import std.conv : octal;
	import std.file : mkdir, mkdirRecurse, setAttributes, write;
	import cydo.agent.drivers.agy : AgyAgent, AgySession, attachAgyUsageScopeFixture;
	import cydo.agent.process : liveAgentProcesses, withAgentProcessRegistryForTest;
	import cydo.agent.session : EndMode;
	import cydo.foundation.testing : HangGuard, TestDir;
	import cydo.runtime.launch.environment : resolveNativeHistoryProfile;
	import cydo.runtime.launch.types : ResolvedSandbox;

	auto scratch = TestDir("agy-usage-freeze");
	enum scopePath = "/run-agy.scope";
	auto scopeDir = scratch.path ~ scopePath;
	mkdir(scopeDir);
	write(scopeDir ~ "/memory.events.local", "oom 0\noom_kill 0\n");
	write(scopeDir ~ "/cgroup.procs", "");
	write(scopeDir ~ "/cgroup.freeze", "0");

	auto agent = new AgyAgent;
	ResolvedSandbox sandbox;
	sandbox.env["HOME"] = scratch.path;
	auto rule = agent.nativeHistoryRule;
	auto profile = resolveNativeHistoryProfile(sandbox, rule);
	mkdirRecurse(profile.root);
	auto launch = testLaunch(sandbox: sandbox, rule: rule, profile: profile,
		spec: ProcessSpec(cwd: scratch.path), executable: scratch.path ~ "/agy").launch;
	write(launch.executablePath, q"SH
#!/bin/sh
if [ "$1" = usage ]; then
	printf '%s\n' '{"command":{"name":"usage","data":{"groups":[{"name":"Gemini","buckets":[{"id":"test","window":"5h","remaining_fraction":0.95,"reset_time":"1970-01-01T00:00:00Z"}]}]}}}'
	exit
fi
while IFS= read -r line; do :; done
SH");
	setAttributes(launch.executablePath, octal!700);

	withAgentProcessRegistryForTest({
		auto fixture = new UsageTestFixture;
		fixture.configure("{agy: {driver: agy, usage_polling_period: never}}");
		auto session = cast(AgySession) agent.createSession(1, null, launch);
		auto guard = HangGuard("Antigravity usage polling across freeze and thaw", { session.end(EndMode.terminate); });
		scope (exit) guard.cancel();
		session.onExit = (int) { guard.cancel(); };
		bool polledAfterThaw;
		session.onWorkerSpawned = {
			attachAgyUsageScopeFixture(session, scratch.path, scopePath, {
				fixture.service.sessionStarted(1, session, "agy", AgentDriver.agy);
				fixture.configure("{agy: {driver: agy, usage_polling_period: {timespan: {seconds: 5}}}}");
				assert(liveAgentProcesses().length == 1);

				session.setFrozen(true);
				fixture.fire();
				assert(liveAgentProcesses().length == 1);
				session.setFrozen(false);
				fixture.fire();
				assert(liveAgentProcesses().length == 2);
				polledAfterThaw = true;
				session.end(EndMode.terminate);
			});
		};
		socketManager.loop();
		guard.assertNotFired();
		assert(polledAfterThaw);
	});
}

@("Time-only polling skips an unavailable source and resumes when it thaws")
unittest
{
	auto fixture = new UsageTestFixture;
	enum config = "{claude: {usage_polling_period: {timespan: {seconds: 5}}}}";
	fixture.configure(config);
	auto source = new TestUsageSource;
	fixture.service.sessionStarted(1, source, "claude", AgentDriver.claude);
	source.settle();
	source.running = false;

	fixture.fire();
	assert(source.requests == 1 && fixture.delay == 5.seconds);
	fixture.configure(config);
	fixture.service.observeEvent(1, `{"type":"turn/result"}`);
	fixture.service.sessionStarted(2, source, "claude", AgentDriver.claude);
	fixture.service.sessionEnded(2);
	fixture.fire();
	assert(source.requests == 1 && fixture.delay == 5.seconds);

	source.running = true;
	fixture.fire();
	assert(source.requests == 2);
	source.settle();
	fixture.service.sessionEnded(1);
	assert(fixture.timer is null);
}

unittest
{
	import core.time : seconds;

	auto fixture = new UsageTestFixture;
	enum longPeriod = "{claude: {usage_polling_period: {timespan: {seconds: 10}}}}";
	enum shortPeriod = "{claude: {usage_polling_period: {timespan: {seconds: 5}}}}";
	fixture.configure(longPeriod);
	auto source = new TestUsageSource;
	fixture.service.sessionStarted(1, source, "claude", AgentDriver.claude);
	source.settle();

	auto deadline = fixture.now + fixture.delay;
	auto timer = fixture.timer;
	fixture.now += 3.seconds;
	fixture.configure(longPeriod);
	assert(fixture.timer is timer);
	assert(fixture.arms == 1);

	fixture.configure(shortPeriod);
	assert(fixture.arms == 2);
	assert(fixture.delay == 2.seconds);
	fixture.fire();
	assert(fixture.now == deadline - 5.seconds);
	assert(source.requests == 2);
}

unittest
{
	import core.exception : AssertError;
	import std.exception : assertThrown;

	auto fixture = new UsageTestFixture;
	fixture.service.sessionStarted(1, new TestUsageSource, "claude", AgentDriver.claude);
	assertThrown!AssertError(fixture.service.observeEvent(1, `{"type":"session/rate_limit"`));
}

unittest
{
	import std.exception : assertThrown;
	import cydo.protocol : AgentUsageMessage;

	auto fixture = new UsageTestFixture;
	fixture.service.sessionStarted(1, new TestUsageSource, "claude", AgentDriver.claude);
	assertThrown!Exception(fixture.service.observeEvent(1, `{}`));
	fixture.service.observeEvent(1, `{"type":"turn/result"}`);
	assert(fixture.service.snapshotMessages().length == 0);

	fixture.service.observeReport(1, PlanUsageReport(null, false, "2099-01-01T00:00:00Z"));
	assert(fixture.broadcasts.length == 1);
	assert(jsonParse!AgentUsageMessage(fixture.service.snapshotMessages()[0]).credential_expires_at
		== "2099-01-01T00:00:00Z");
}

unittest
{
	import core.time : seconds;
	import std.conv : to;

	auto fixture = new UsageTestFixture;
	fixture.configure("{claude: {usage_polling_period: {turns: 1}}}");
	auto source = new TestUsageSource;
	fixture.service.sessionStarted(1, source, "claude", AgentDriver.claude);
	fixture.now += 1.seconds;
	fixture.service.observeReport(1, toPlanUsageReport(jsonParse!RateLimitInfo(
		`{"rateLimitType":"five_hour","utilization":0.42}`)));
	fixture.now += 1.seconds;
	source.settle();

	auto window = wireRow(fixture.service.snapshotMessages()[0], "five_hour");
	assert(to!double(window["measure"]["utilization"].toString()) == 42);
	assert(fixture.broadcasts.length == 1);
}

unittest
{
	auto fixture = new UsageTestFixture;
	fixture.configure("{claude: {usage_polling_period: {turns: 1}}}");
	auto source = new TestUsageSource;
	fixture.service.sessionStarted(1, source, "claude", AgentDriver.claude);
	assert(source.requests == 1);
	source.settle();

	fixture.service.observeEvent(1, `{"type":"turn/noop"}`);
	assert(source.requests == 1);
	assert(fixture.service.schedules_["claude"].turnsSinceRefresh == 0);
	fixture.service.observeEvent(1, `{"type":"turn/result"}`);
	assert(source.requests == 2);
}

unittest
{
	auto fixture = new UsageTestFixture;
	fixture.service.sessionStarted(1, new TestUsageSource, "claude", AgentDriver.claude);
	fixture.service.observeReport(1, toPlanUsageReport(jsonParse!RateLimitInfo(
		`{"rateLimitType":"five_hour","utilization":0.94,"resetsAt":120}`)));
	assert(fixture.delay == 20.seconds);
	fixture.service.observeReport(1, toPlanUsageReport(jsonParse!RateLimitInfo(
		`{"rateLimitType":"seven_day","utilization":0.40,"resetsAt":110}`)));
	assert(fixture.delay == 10.seconds);
	assert(fixture.cancels == 1);

	fixture.fire();
	assert(fixture.broadcasts.length == 3);
	auto message = fixture.broadcasts[$ - 1];
	auto week = wireRow(message, "seven_day");
	assert("utilization" !in week["measure"]);
	assert(week["resets_at"].integer == 110);
	assert("utilization" in wireRow(message, "five_hour")["measure"]);
	assert(fixture.delay == 10.seconds);

	fixture.fire();
	assert(fixture.broadcasts.length == 4);
	assert("utilization" !in wireRow(fixture.broadcasts[$ - 1], "five_hour")["measure"]);
	assert(fixture.timer is null);
}

unittest
{
	import core.time : hours;
	import std.json : parseJSON;

	auto fixture = new UsageTestFixture;
	fixture.service.sessionStarted(1, new TestUsageSource, "claude", AgentDriver.claude);
	fixture.service.sessionStarted(2, new TestUsageSource, "personal", AgentDriver.claude);
	fixture.service.observeReport(1, toPlanUsageReport(jsonParse!RateLimitInfo(
		`{"rateLimitType":"five_hour","utilization":0.94,"resetsAt":86500}`)));
	assert(fixture.delay == 24.hours);
	auto initial = parseJSON(fixture.broadcasts[0]);
	assert("utilization" in wireRow(fixture.broadcasts[0], "five_hour")["measure"]);

	fixture.now += 1.seconds;
	fixture.nowUnix = 86501;
	fixture.service.observeReport(2, toPlanUsageReport(jsonParse!RateLimitInfo(
		`{"rateLimitType":"seven_day","utilization":0.4,"resetsAt":86511}`)));
	assert(fixture.cancels == 1);
	assert(fixture.arms == 2);
	assert(fixture.delay == 10.seconds);
	assert(fixture.broadcasts.length == 3);
	auto rollover = parseJSON(fixture.broadcasts[$ - 1]);
	assert(rollover["agent"].str == "claude");
	assert(rollover["updated_at"] == initial["updated_at"]);
	assert("utilization" !in wireRow(fixture.broadcasts[$ - 1], "five_hour")["measure"]);

	fixture.fire();
	assert(fixture.timer is null);
	assert(fixture.broadcasts.length == 4);
	assert(parseJSON(fixture.broadcasts[$ - 1])["agent"].str == "personal");
}

unittest
{
	import std.json : parseJSON;

	foreach (duplicatePoll; [false, true])
	{
		auto fixture = new UsageTestFixture;
		auto personal = new TestUsageSource;
		fixture.service.sessionStarted(1, new TestUsageSource, "claude", AgentDriver.claude);
		fixture.service.sessionStarted(2, personal, "personal", AgentDriver.claude);
		auto personalPush = toPlanUsageReport(jsonParse!RateLimitInfo(
			`{"rateLimitType":"five_hour","utilization":0.25}`));

		if (duplicatePoll)
		{
			fixture.configure("{claude: {usage_polling_period: never}, "
				~ "personal: {driver: claude, usage_polling_period: {turns: 1}}}");
			fixture.service.observeEvent(2, `{"type":"turn/result"}`);
			personal.settle();
		}
		else
			fixture.service.observeReport(2, personalPush);

		fixture.service.observeReport(1, toPlanUsageReport(jsonParse!RateLimitInfo(
		`{"rateLimitType":"five_hour","utilization":0.94,"resetsAt":120}`)));
		assert(fixture.delay == 20.seconds);
		assert(fixture.broadcasts.length == 2);

		if (duplicatePoll)
			fixture.service.observeEvent(2, `{"type":"turn/result"}`);
		fixture.now += 1.seconds;
		fixture.nowUnix = 121;
		if (duplicatePoll)
			personal.settle();
		else
			fixture.service.observeReport(2, personalPush);

		assert(fixture.timer is null);
		assert(fixture.broadcasts.length == 3);
		auto expired = parseJSON(fixture.broadcasts[$ - 1]);
		assert(expired["agent"].str == "claude");
		assert("utilization" !in wireRow(fixture.broadcasts[$ - 1], "five_hour")["measure"]);
	}
}

unittest
{
	auto fixture = new UsageTestFixture;
	fixture.service.sessionStarted(1, new TestUsageSource, "claude", AgentDriver.claude);
	fixture.service.observeReport(1, toPlanUsageReport(jsonParse!RateLimitInfo(
		`{"rateLimitType":"five_hour","utilization":0.94,"resetsAt":120}`)));
	fixture.fire();
	assert(fixture.nowUnix == 120);
	assert(fixture.timer is null);
	assert(fixture.broadcasts.length == 2);

	fixture.nowUnix = 115;
	auto snapshots = fixture.service.snapshotMessages();
	assert(snapshots == fixture.broadcasts[0 .. 1]);
	assert(fixture.delay == 5.seconds);
	assert(fixture.arms == 2);
	fixture.fire();
	assert(fixture.timer is null);
	assert(fixture.broadcasts.length == 3);
	assert("utilization" !in wireRow(fixture.broadcasts[$ - 1], "five_hour")["measure"]);
}

unittest
{
	import core.time : minutes;

	auto fixture = new UsageTestFixture(false);
	fixture.configure("{claude: {}, disabled: {driver: claude, usage_polling_period: never}}");
	auto enabled = new TestUsageSource;
	auto disabled = new TestUsageSource;
	fixture.service.sessionStarted(1, enabled, "claude", AgentDriver.claude);
	assert(enabled.requests == 1);
	assert(fixture.delay == 20.minutes);
	enabled.settle();

	fixture.now += 1.seconds;
	fixture.service.sessionStarted(2, disabled, "disabled", AgentDriver.claude);
	fixture.service.observeEvent(2, `{"type":"turn/result"}`);
	assert(enabled.requests == 1);
	assert(disabled.requests == 0);
	fixture.fire();
	assert(enabled.requests == 2);
	assert(disabled.requests == 0);
	enabled.settle();

	fixture.service.observeEvent(1, `{"type":"turn/result"}`);
	assert(enabled.requests == 3);
}

unittest
{
	auto fixture = new UsageTestFixture;
	auto source = new TestUsageSource;
	fixture.service.sessionStarted(1, source, "claude", AgentDriver.claude);
	fixture.service.observeReport(1, toPlanUsageReport(jsonParse!RateLimitInfo(
		`{"rateLimitType":"five_hour","utilization":0.94,"resetsAt":120}`)));
	assert(fixture.timer !is null);
	assert(fixture.broadcasts.length == 1);
	assert("utilization" in wireRow(fixture.broadcasts[0], "five_hour")["measure"]);

	fixture.nowUnix = 121;
	fixture.service.observeEvent(1, `{"type":"turn/result"}`);

	assert(fixture.broadcasts.length == 2);
	auto expired = wireRow(fixture.broadcasts[1], "five_hour");
	assert("utilization" !in expired["measure"]);
	assert(expired["resets_at"].integer == 120);
	assert(source.requests == 0);
	assert(fixture.timer is null);
}

unittest
{
	import cydo.protocol : AgentUsageMessage;

	auto fixture = new UsageTestFixture;
	fixture.service.sessionStarted(1, new TestUsageSource, "claude", AgentDriver.claude);
	fixture.service.observeReport(1, toPlanUsageReport(jsonParse!RateLimitInfo(
		`{"rateLimitType":"five_hour","utilization":0.94,"resetsAt":12000000000}`)));
	assert(fixture.timer !is null);
	assert(fixture.deadline == fixture.now + int.max.msecs);
	assert(fixture.broadcasts.length == 1);
	auto window = jsonParse!AgentUsageMessage(fixture.broadcasts[0]).rows[0];
	assert(window.id == "five_hour");
	assert(window.measure.utilization.get == 94);
	assert(window.resets_at.get == 12_000_000_000);

	fixture.fire();
	assert(fixture.timer !is null);
	assert(fixture.deadline == fixture.now + int.max.msecs);
	assert(fixture.broadcasts.length == 1);

	fixture.nowUnix = 12_000_000_000 - fixture.delay.total!"seconds" - 7;
	fixture.fire();
	assert(fixture.delay == 7.seconds);
	assert(fixture.broadcasts.length == 1);

	fixture.fire();
	assert(fixture.timer is null);
	assert(fixture.broadcasts.length == 2);
	window = jsonParse!AgentUsageMessage(fixture.broadcasts[1]).rows[0];
	assert(window.measure.utilization.isNull);
	assert(window.resets_at.get == 12_000_000_000);
}

unittest
{
	import cydo.domain.usage.claude_usage : parseClaudeUsageReport;
	import cydo.protocol : AgentUsageMessage;

	auto fixture = new UsageTestFixture;
	fixture.configure("{claude: {usage_polling_period: {turns: 2}}}");
	auto source = new TestUsageSource;
	fixture.service.sessionStarted(1, source, "claude", AgentDriver.claude);
	assert(source.requests == 1);
	source.pending.fulfill(toPlanUsageReport(parseClaudeUsageReport(
		`{"rate_limits_available":true,"rate_limits":{
			"five_hour":{"utilization":25,"resets_at":"2350-04-07T21:20:00Z"}}}`)));
	drainNextTicks();
	assert(fixture.timer !is null);
	assert(fixture.deadline == fixture.now + int.max.msecs);
	assert(fixture.broadcasts.length == 1);
	auto window = jsonParse!AgentUsageMessage(fixture.broadcasts[0]).rows[0];
	assert(window.id == "five_hour");
	assert(window.measure.utilization.get == 25);
	assert(window.resets_at.get == 12_000_000_000);

	fixture.fire();
	assert(fixture.timer !is null);
	assert(fixture.deadline == fixture.now + int.max.msecs);
	assert(fixture.broadcasts.length == 1);

	fixture.nowUnix = 12_000_000_000 - fixture.delay.total!"seconds" - 7;
	fixture.fire();
	assert(fixture.delay == 7.seconds);
	assert(fixture.broadcasts.length == 1);

	fixture.fire();
	assert(fixture.timer is null);
	assert(fixture.broadcasts.length == 2);
	window = jsonParse!AgentUsageMessage(fixture.broadcasts[1]).rows[0];
	assert(window.measure.utilization.isNull);
	assert(window.resets_at.get == 12_000_000_000);
}

unittest
{
	foreach (rejectStartup; [false, true])
	{
		auto fixture = new UsageTestFixture;
		fixture.configure("{claude: {usage_polling_period: {turns: 1}}}");
		auto source = new TestUsageSource;
		fixture.service.sessionStarted(1, source, "claude", AgentDriver.claude);
		assert(source.requests == 1);

		fixture.service.observeEvent(1, `{"type":"turn/result"}`);
		assert(source.requests == 1);

		if (rejectStartup)
		{
			source.pending.reject(new Exception("Startup usage request failed"));
			drainNextTicks();
		}
		else
			source.settle();
		assert(source.requests == 2);

		source.settle();
		assert(source.requests == 2);
		assert(fixture.timer is null);
	}
}

unittest // A deferred refresh goes to the session that completed the turn.
{
	auto fixture = new UsageTestFixture;
	fixture.configure("{claude: {usage_polling_period: {turns: 1}}}");
	auto older = new TestUsageSource;
	auto newer = new TestUsageSource;
	fixture.service.sessionStarted(1, older, "claude", AgentDriver.claude);
	older.settle();
	fixture.now += 1.seconds;
	fixture.service.sessionStarted(2, newer, "claude", AgentDriver.claude);

	fixture.service.observeEvent(1, `{"type":"turn/result"}`);
	assert(older.requests == 1);
	assert(newer.requests == 1);

	newer.settle();
	assert(older.requests == 2);
	assert(newer.requests == 1);
	older.settle();
}

unittest // A deferred refresh falls back when the completing session cannot poll.
{
	foreach (ended; [false, true])
	{
		auto fixture = new UsageTestFixture;
		fixture.configure("{claude: {usage_polling_period: {turns: 1}}}");
		auto older = new TestUsageSource;
		auto newer = new TestUsageSource;
		fixture.service.sessionStarted(1, older, "claude", AgentDriver.claude);
		older.settle();
		fixture.now += 1.seconds;
		fixture.service.sessionStarted(2, newer, "claude", AgentDriver.claude);

		fixture.service.observeEvent(1, `{"type":"turn/result"}`);
		assert(older.requests == 1);
		assert(newer.requests == 1);
		if (ended)
			fixture.service.sessionEnded(1);
		else
			older.running = false;

		newer.settle();
		assert(older.requests == 1);
		assert(newer.requests == 2);
		newer.settle();
	}
}

unittest // Overlapping turns produce one refresh for the last session to complete a turn.
{
	auto fixture = new UsageTestFixture;
	fixture.configure("{claude: {usage_polling_period: {turns: 1}}}");
	auto oldest = new TestUsageSource;
	auto middle = new TestUsageSource;
	auto newest = new TestUsageSource;
	fixture.service.sessionStarted(1, oldest, "claude", AgentDriver.claude);
	oldest.settle();
	fixture.now += 1.seconds;
	fixture.service.sessionStarted(2, middle, "claude", AgentDriver.claude);
	middle.settle();
	fixture.now += 1.seconds;
	fixture.service.sessionStarted(3, newest, "claude", AgentDriver.claude);

	fixture.service.observeEvent(2, `{"type":"turn/result"}`);
	fixture.service.observeEvent(1, `{"type":"turn/result"}`);
	assert(oldest.requests == 1);
	assert(middle.requests == 1);
	assert(newest.requests == 1);

	newest.settle();
	assert(oldest.requests == 2);
	assert(middle.requests == 1);
	assert(newest.requests == 1);

	oldest.settle();
	assert(oldest.requests == 2);
	assert(middle.requests == 1);
	assert(newest.requests == 1);
}

unittest
{
	import cydo.agent.process : DiagnosticTestLogger;
	import std.logger.core : LogLevel, stdThreadLocalLog;

	auto previousLog = stdThreadLocalLog;
	scope (exit) stdThreadLocalLog = previousLog;
	foreach (closed; [false, true])
	{
		auto log = new DiagnosticTestLogger(closed ? LogLevel.trace : LogLevel.error);
		stdThreadLocalLog = log;

		auto fixture = new UsageTestFixture;
		fixture.configure("{claude: {usage_polling_period: {turns: 1}}}");
		auto source = new TestUsageSource;
		fixture.service.sessionStarted(1, source, "claude", AgentDriver.claude);
		assert(source.requests == 1);
		fixture.service.sessionEnded(1);

		const message = closed ? "Usage source closed" : "Startup usage request failed";
		source.pending.reject(closed ? new PlanUsageSourceClosed(message) : new Exception(message));
		drainNextTicks();
		assert(log.messages == ["Plan usage refresh for claude: " ~ message]);
	}
}

unittest
{
	auto fixture = new UsageTestFixture;
	fixture.configure("{claude: {usage_polling_period: {turns: 1}}}");
	auto draining = new TestUsageSource;
	auto live = new TestUsageSource;
	fixture.service.sessionStarted(1, draining, "claude", AgentDriver.claude);
	assert(draining.requests == 1);
	draining.settle();

	fixture.service.sessionStarted(2, live, "claude", AgentDriver.claude);
	assert(live.requests == 1);
	live.settle();

	draining.running = false;
	fixture.service.observeEvent(1, `{"type":"turn/result"}`);
	assert(draining.requests == 1);
	assert(live.requests == 2);
	live.settle();
}

unittest // A session keeps polling on its driver's default after its agent is removed.
{
	import core.time : minutes;

	auto fixture = new UsageTestFixture;
	fixture.configure("{custom: {driver: claude, usage_polling_period: never}}");
	auto source = new TestUsageSource;
	fixture.service.sessionStarted(1, source, "custom", AgentDriver.claude);
	assert(source.requests == 0 && fixture.timer is null);

	fixture.configure("{}");
	assert(fixture.delay == 20.minutes);
	fixture.service.observeEvent(1, `{"type":"turn/result"}`);
	assert(source.requests == 1);
}

unittest // A poll failure publishes an error even for an agent without rows.
{
	import std.json : parseJSON;

	auto fixture = new UsageTestFixture;
	fixture.configure("{claude: {usage_polling_period: {turns: 1}}}");
	auto source = new TestUsageSource;
	fixture.service.sessionStarted(1, source, "claude", AgentDriver.claude);
	source.pending.reject(new Exception("Usage request failed"));
	drainNextTicks();

	assert(fixture.reports.length == 0);
	assert(fixture.broadcasts.length == 1);
	auto message = parseJSON(fixture.broadcasts[0]);
	assert(message["agent"].str == "claude");
	assert(message["error"].str == "Usage request failed");
	assert(message["rows"].array.length == 0);
	assert(fixture.service.snapshotMessages() == fixture.broadcasts);
}

unittest // Closing a usage source does not publish an error.
{
	auto fixture = new UsageTestFixture;
	fixture.configure("{claude: {usage_polling_period: {turns: 1}}}");
	auto source = new TestUsageSource;
	fixture.service.sessionStarted(1, source, "claude", AgentDriver.claude);
	source.pending.reject(new PlanUsageSourceClosed("Usage source closed"));
	drainNextTicks();

	assert(fixture.broadcasts.length == 0);
	assert(fixture.service.snapshotMessages().length == 0);
}

unittest // Successful empty polls clear a refresh error, even with no rows to merge.
{
	import std.json : parseJSON;
	import cydo.domain.usage.claude_usage : parseClaudeUsageReport;

	foreach (reply; [
		`{"rate_limits_available":true,"rate_limits":null}`,
		`{"rate_limits_available":false,"rate_limits":null}`,
	])
	{
		auto fixture = new UsageTestFixture;
		fixture.configure("{claude: {usage_polling_period: {turns: 1}}}");
		auto source = new TestUsageSource;
		fixture.service.sessionStarted(1, source, "claude", AgentDriver.claude);
		source.pending.reject(new Exception("Usage request failed"));
		drainNextTicks();
		assert(fixture.broadcasts.length == 1);

		fixture.service.observeEvent(1, `{"type":"turn/result"}`);
		assert(source.requests == 2);
		source.pending.fulfill(toPlanUsageReport(parseClaudeUsageReport(reply)));
		drainNextTicks();

		assert(fixture.broadcasts.length == 2);
		auto message = parseJSON(fixture.broadcasts[1]);
		assert("error" !in message);
		assert(message["rows"].array.length == 0);
		assert(fixture.service.snapshotMessages() == fixture.broadcasts[1 .. 2]);
	}
}

unittest // Successful no-cap polls alone leave no usage state.
{
	auto fixture = new UsageTestFixture;
	fixture.configure("{claude: {usage_polling_period: {turns: 1}}}");
	auto source = new TestUsageSource;
	fixture.service.sessionStarted(1, source, "claude", AgentDriver.claude);
	source.pending.fulfill(PlanUsageReport.init);
	drainNextTicks();
	fixture.service.observeEvent(1, `{"type":"turn/result"}`);
	assert(source.requests == 2);
	source.pending.fulfill(PlanUsageReport.init);
	drainNextTicks();

	assert(fixture.broadcasts.length == 0);
	assert(fixture.service.snapshotMessages().length == 0);
}

unittest // A valid push clears a rejected push.
{
	import std.json : parseJSON;

	auto fixture = new UsageTestFixture;
	fixture.service.sessionStarted(1, new TestUsageSource, "claude", AgentDriver.claude);
	fixture.service.observeRejection(1, "Usage push failed");
	assert(fixture.broadcasts.length == 1);
	assert(parseJSON(fixture.broadcasts[0])["error"].str == "Usage push failed");

	fixture.service.observeReport(1, toPlanUsageReport(jsonParse!RateLimitInfo(
		`{"rateLimitType":"five_hour","utilization":0.42}`)));
	assert(fixture.broadcasts.length == 2);
	assert("error" !in parseJSON(fixture.broadcasts[1]));
	assert(wireRow(fixture.broadcasts[1], "five_hour")["id"].str == "five_hour");
	assert(fixture.service.snapshotMessages() == fixture.broadcasts[1 .. 2]);
}

unittest // A valid push publishes rows while leaving a poll failure visible.
{
	import std.json : parseJSON;

	auto fixture = new UsageTestFixture;
	fixture.configure("{claude: {usage_polling_period: {turns: 1}}}");
	auto source = new TestUsageSource;
	fixture.service.sessionStarted(1, source, "claude", AgentDriver.claude);
	source.pending.reject(new Exception("Usage request failed"));
	drainNextTicks();

	fixture.service.observeReport(1, toPlanUsageReport(jsonParse!RateLimitInfo(
		`{"rateLimitType":"five_hour","utilization":0.42}`)));
	assert(fixture.broadcasts.length == 2);
	assert(parseJSON(fixture.broadcasts[1])["error"].str == "Usage request failed");
	assert(wireRow(fixture.broadcasts[1], "five_hour")["id"].str == "five_hour");
	assert(fixture.service.snapshotMessages() == fixture.broadcasts[1 .. 2]);
}

unittest // A validation failure during poll conversion becomes a usage error.
{
	import std.exception : collectException;
	import std.json : parseJSON;
	import cydo.domain.usage.claude_usage : parseClaudeUsageReport;

	auto fixture = new UsageTestFixture;
	fixture.configure("{claude: {usage_polling_period: {turns: 1}}}");
	auto source = new TestUsageSource;
	fixture.service.sessionStarted(1, source, "claude", AgentDriver.claude);

	auto reply = parseClaudeUsageReport(`{"rate_limits_available":true,"rate_limits":{
		"model_scoped":[
			{"display_name":"Fable","utilization":10,"resets_at":null},
			{"display_name":"Fable","utilization":20,"resets_at":null}
		]}}`);
	auto error = collectException(toPlanUsageReport(reply));
	assert(error !is null && error.msg == "Duplicate usage row ID model_scoped:Fable");
	source.pending.reject(error);
	drainNextTicks();

	assert(fixture.broadcasts.length == 1);
	assert(parseJSON(fixture.broadcasts[0])["error"].str == error.msg);
}

unittest // Codex's default refreshes at startup and on the timer.
{
	import core.time : minutes;

	auto fixture = new UsageTestFixture(false);
	fixture.configure("{codex: {driver: codex}}");
	auto source = new TestUsageSource;
	fixture.service.sessionStarted(1, source, "codex", AgentDriver.codex);
	assert(source.requests == 1);
	source.pending.fulfill(PlanUsageReport.init);
	drainNextTicks();
	assert(fixture.delay == 20.minutes);

	foreach (turn; 0 .. 2)
		fixture.service.observeEvent(1, `{"type":"turn/result"}`);
	assert(source.requests == 1 && fixture.delay == 20.minutes);

	fixture.fire();
	assert(source.requests == 2);
	source.pending.fulfill(PlanUsageReport.init);
	drainNextTicks();
	assert(fixture.delay == 20.minutes);
}

unittest // An unsupported registration replaces old usage until a supported source reports again.
{
	import std.json : parseJSON;

	auto fixture = new UsageTestFixture;
	fixture.configure("{agy: {usage_polling_period: {turns: 1, timespan: {seconds: 2}}}}");
	enum reason = "agy can only report quota for its default profile";

	auto supported = new TestUsageSource;
	fixture.service.sessionStarted(1, supported, "agy", AgentDriver.agy);
	supported.settle();
	assert(fixture.service.rowsFor("agy", fixture.nowUnix).length == 1);
	fixture.service.sessionEnded(1);
	assert(fixture.timer is null);
	auto priorArms = fixture.arms;

	auto first = new TestUsageSource;
	first.unsupportedReason = reason;
	fixture.service.sessionStarted(2, first, "agy", AgentDriver.agy);
	assert(fixture.broadcasts.length == 2);
	auto message = parseJSON(fixture.broadcasts[$ - 1]);
	assert(message["agent"].str == "agy" && message["rows"].array.length == 0);
	assert(message["error"].str == reason);
	assert(fixture.service.snapshotMessages() == fixture.broadcasts[$ - 1 .. $]);
	assert(fixture.service.rowsFor("agy", fixture.nowUnix).length == 0);

	auto second = new TestUsageSource;
	second.unsupportedReason = reason;
	fixture.now += 3.seconds;
	fixture.nowUnix += 3;
	fixture.service.sessionStarted(3, second, "agy", AgentDriver.agy);
	fixture.service.observeEvent(2, `{"type":"turn/result"}`);
	fixture.service.observeEvent(3, `{"type":"turn/result"}`);
	assert(fixture.broadcasts.length == 2);
	assert(fixture.arms == priorArms && first.requests == 0 && second.requests == 0);

	fixture.service.sessionEnded(2);
	fixture.service.sessionEnded(3);
	auto recovered = new TestUsageSource;
	fixture.service.sessionStarted(4, recovered, "agy", AgentDriver.agy);
	recovered.settle("seven_day");
	assert(fixture.broadcasts.length == 3);
	auto fresh = parseJSON(fixture.broadcasts[$ - 1]);
	assert("error" !in fresh && fresh["rows"].array.length == 1);
	assert(fixture.service.snapshotMessages() == fixture.broadcasts[$ - 1 .. $]);
	auto freshRows = fixture.service.rowsFor("agy", fixture.nowUnix);
	assert(freshRows.length == 1 && freshRows[0].row.id == "seven_day");
}

unittest // The broadcast and snapshot both identify the account used for history.
{
	import cydo.protocol : AgentUsageMessage;

	auto fixture = new UsageTestFixture;
	fixture.service.sessionStarted(1, new TestUsageSource, "personal", AgentDriver.claude);
	fixture.service.observeReport(1, PlanUsageReport(null, false, "2099-01-01T00:00:00Z"));
	auto message = jsonParse!AgentUsageMessage(fixture.broadcasts[0]);
	assert(message.agent == "personal" && message.provider_account_label == "shared");
	assert(fixture.service.snapshotMessages()[0] == fixture.broadcasts[0]);
}
