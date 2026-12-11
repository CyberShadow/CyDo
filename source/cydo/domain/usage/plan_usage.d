module cydo.domain.usage.plan_usage;

import core.time : Duration;
import std.typecons : Nullable;

import ae.utils.promise : Promise;

public import cydo.runtime.config : driverSupportsPlanUsage;

public import cydo.protocol : PlanUsageMeasureKind, PlanUsageStatus;

struct PlanUsageMeasure
{
	PlanUsageMeasureKind kind;
	Nullable!double utilization;
}

struct PlanUsageRow
{
	string id;
	string label;
	Nullable!(immutable(string)[]) models;
	PlanUsageMeasure measure;
	Nullable!long resetsAt;
	Nullable!Duration period;
	Nullable!PlanUsageStatus status;
}

struct PlanUsageReport
{
	PlanUsageRow[] rows;
	bool complete;
	string credentialExpiresAt;
}

void validate(ref const PlanUsageReport report)
{
	import std.exception : enforce;
	import std.math : isFinite;

	bool[string] ids;
	foreach (ref row; report.rows)
	{
		enforce(row.id.length != 0, "Empty usage row ID");
		enforce(row.label.length != 0, "Empty usage row label");
		enforce(row.models.isNull || row.models.get.length != 0, "Empty usage row models");
		enforce(row.period.isNull || row.period.get > Duration.zero, "Nonpositive usage row period");
		if (!row.measure.utilization.isNull)
		{
			const value = row.measure.utilization.get;
			enforce(isFinite(value) && value >= 0 && value <= 100, "Invalid usage row utilization");
		}
		enforce(row.id !in ids, "Duplicate usage row ID " ~ row.id);
		ids[row.id] = true;
	}
}

interface PlanUsageSource
{
	@property void onPlanUsage(void delegate(PlanUsageReport) callback);
	@property void onPlanUsageRejected(void delegate(string reason) callback);
	Promise!PlanUsageReport requestPlanUsage();
	@property bool planUsageAvailable();
	@property string planUsageUnsupportedReason();
}

class PlanUsageSourceClosed : Exception
{
	this(string message)
	{
		super(message);
	}
}

unittest
{
	import core.time : seconds;
	import std.exception : assertThrown;

	auto row = PlanUsageRow(id: "opaque", label: "Limit");
	auto report = PlanUsageReport([row]);
	validate(report);
	foreach (bad; [
		PlanUsageRow(label: "Limit"),
		PlanUsageRow(id: "opaque"),
		PlanUsageRow(id: "opaque", label: "Limit", models: Nullable!(immutable(string)[])([])),
		PlanUsageRow(id: "opaque", label: "Limit", period: Nullable!Duration(0.seconds)),
		PlanUsageRow(id: "opaque", label: "Limit", period: Nullable!Duration(-1.seconds)),
		PlanUsageRow(id: "opaque", label: "Limit",
			measure: PlanUsageMeasure(PlanUsageMeasureKind.percent, Nullable!double(101))),
		PlanUsageRow(id: "opaque", label: "Limit",
			measure: PlanUsageMeasure(PlanUsageMeasureKind.percent, Nullable!double(double.nan))),
	])
	{
		report.rows[0] = bad;
		assertThrown!Exception(validate(report));
	}
	report.rows = [row, row];
	assertThrown!Exception(validate(report));
}
