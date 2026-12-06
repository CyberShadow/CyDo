module cydo.domain.usage.plan_usage;

import core.time : Duration;
import std.typecons : Nullable;

import ae.utils.promise : Promise;

public import cydo.runtime.config : driverSupportsPlanUsage, planAccountWindows;

public import cydo.protocol : PlanUsageStatus, PlanWindowScope;

struct PlanUsageWindow
{
	string id;
	string label;
	PlanWindowScope scope_;
	Duration length;
	Nullable!double utilization;
	Nullable!long resetsAt;
	Nullable!PlanUsageStatus status;
}

struct PlanUsageReport
{
	PlanUsageWindow[] windows;
	bool modelScopedComplete;
	string credentialExpiresAt;
}

interface PlanUsageSource
{
	@property void onPlanUsage(void delegate(PlanUsageReport) callback);
	Promise!PlanUsageReport requestPlanUsage();
	@property bool planUsageAvailable();
}

class PlanUsageSourceClosed : Exception
{
	this(string message)
	{
		super(message);
	}
}
