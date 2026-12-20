module cydo.server.live_model;

import std.typecons : Nullable, nullable;

import ae.utils.promise : Promise;

import cydo.agent.resolver : displayNameForDriver;
import cydo.agent.session : LiveSwitchSession, ModelChange, NativeModelRefusal, UnsupportedModelEffort, satisfies;
import cydo.domain.tasks.model : TaskData;
import cydo.protocol : LiveModelStatus, TaskOverrides;
import cydo.server.task_settings : TaskSettings;
import cydo.runtime.config : ModelSpec, ModelSpecFields, driverSupportsEffort;
import cydo.workflow.sessions.task_runner : TaskSessionRunner;

package(cydo.server):

final class LiveModelSync
{
	private TaskSessionRunner delegate() runner;
	private TaskData* delegate(int tid) getTask;
	private TaskSettings settings;
	private void delegate(int tid) publish;
	private void delegate(int tid) scheduleOutbox;
	private void delegate(Exception) failFast;

	this(TaskSessionRunner delegate() runner, TaskData* delegate(int tid) getTask,
		TaskSettings settings,
		void delegate(int tid) publish, void delegate(int tid) scheduleOutbox, void delegate(Exception) failFast)
	{
		this.runner = runner;
		this.getTask = getTask;
		this.settings = settings;
		this.publish = publish;
		this.scheduleOutbox = scheduleOutbox;
		this.failFast = failFast;
	}

	void reconcileAll()
	{
		foreach (tid; runner().liveModelTaskIds())
			reconcile(tid, true, false);
	}

	void reconcile(int tid) { reconcile(tid, false, false); }

	void markDue(int tid)
	{
		if (auto binding = runner().sessionBinding(tid))
			binding.liveModel.due = true;
	}

	void reconcileReported(int tid, bool classifyOnly) { reconcile(tid, classifyOnly, classifyOnly); }

	private void reconcile(int tid, bool forcePublish, bool classifyOnly)
	{
		auto binding = runner().sessionBinding(tid);
		if (binding is null || !binding.session.alive)
			return;
		auto task = getTask(tid);
		assert(task !is null);
		// Replacing the driver under native history is outside docs/assumptions.md.
		if (binding.liveModel.opening || settings.usesDifferentDriver(task, binding.agent.driver))
		{
			if (!binding.liveModel.opening && binding.liveModel.due)
			{
				binding.liveModel.due = false;
				forcePublish = true;
			}
			if (forcePublish)
				publish(tid);
			return;
		}
		auto state = &binding.liveModel;
		if (state.phase == LiveModelStatus.applying)
		{
			state.dirty = true;
			if (forcePublish)
				publish(tid);
			return;
		}
		if (state.due)
		{
			state.due = false;
			publish(tid);
		}
		auto owner = binding.session;
		auto live = cast(LiveSwitchSession) owner;
		auto running = ModelSpec(ModelSpecFields(binding.sessionConfig.model, binding.sessionConfig.effort));
		TaskOverrides saved = task.overrides;

		scope (exit)
			if (!classifyOnly && !runner().liveModelHoldsOutbox(tid) && task.outbox.length)
				scheduleOutbox(tid);

		ModelSpec desired;
		try
			desired = settings.desiredModel(task, saved);
		catch (Exception e)
		{
			showRefusal(tid, task, binding, running, e.msg, force: forcePublish);
			return;
		}
		auto canonical = canonicalDesired(live, desired);
		auto nativeRefusal = state.nativeRefusal;
		state.nativeRefusal = NativeModelRefusal.init;
		if (!state.refusal.isNull && !satisfies(live, desired, canonicalDesired(live, state.refusal.get.selection)))
			state.refusal.nullify();
		if (state.refusal.isNull && nativeRefusal.reason.length
			&& satisfies(live, desired, canonicalDesired(live, nativeRefusal.selection)))
			state.refusal = TaskSessionRunner.ModelRefusal(canonical, nativeRefusal.reason);
		if (!state.refusal.isNull)
		{
			auto refusal = state.refusal.get;
			showRefusal(tid, task, binding, running, refusal.reason, refusal.effortUnsupported, force: forcePublish);
			return;
		}
		if (satisfies(live, desired, running) || wasSelected(live, state.settledFor, canonical))
		{
			state.appliedOverrides = saved;
			transition(tid, state, LiveModelStatus.synced, force: forcePublish);
			return;
		}
		if (!binding.agent.supportsLiveModelChange)
		{
			auto reason = displayNameForDriver(binding.agent.driver)
				~ " can't switch models in a running session. The saved model and effort apply when the task restarts.";
			state.refusal = TaskSessionRunner.ModelRefusal(canonical, reason);
			showRefusal(tid, task, binding, running, reason, force: forcePublish);
			return;
		}
		if (classifyOnly || !owner.modelChangeReady)
		{
			transition(tid, state, LiveModelStatus.waiting, force: forcePublish);
			return;
		}
		ModelChange change;
		if (!satisfies(live, ModelSpec(ModelSpecFields(desired.model, running.effort)), running))
			change.model = desired.model;
		if (!satisfies(live, ModelSpec(ModelSpecFields(running.model, desired.effort)), running) || (!change.model.isNull && desired.effort.length))
			change.effort = desired.effort;
		transition(tid, state, LiveModelStatus.applying);

		void settle(ModelSpec applied, Exception failure)
		{
			auto current = runner().sessionBinding(tid);
			if (current is null || current.session !is owner || !owner.alive)
				return;
			auto newest = &current.liveModel;
			bool retry = newest.dirty;
			newest.dirty = false;
			if (failure is null)
			{
				if (!runner().modelApplied(tid, owner, applied))
					return;
				newest.refusal.nullify();
				newest.appliedOverrides = saved;
				auto settled = canonicalDesired(live, desired);
				if (!newest.nativeRefusal.reason.length || canonicalDesired(live, newest.nativeRefusal.selection) != settled)
					newest.settledFor = settled;
				transition(tid, newest, LiveModelStatus.synced, notify: !retry);
			}
			else
			{
				const effortUnsupported = cast(UnsupportedModelEffort) failure !is null;
				newest.refusal = TaskSessionRunner.ModelRefusal(canonicalDesired(live, desired), failure.msg, effortUnsupported);
				showRefusal(tid, getTask(tid), current, running, failure.msg, effortUnsupported, notify: !retry);
			}
			if (retry)
				reconcile(tid, true, false);
			else if (getTask(tid).outbox.length && !runner().liveModelHoldsOutbox(tid))
				scheduleOutbox(tid);
		}

		Promise!ModelSpec switched;
		try
			switched = owner.setModel(change);
		catch (Exception e)
			return settle(ModelSpec.init, e);
		switched.then((ModelSpec pair) => settle(pair, null), (Exception e) => settle(ModelSpec.init, e)).except(failFast).ignoreResult();
	}

	private void transition(int tid, TaskSessionRunner.LiveModelState* state, LiveModelStatus phase,
		bool notify = true, bool force = false)
	{
		if (state.phase == phase && !force)
			return;
		state.phase = phase;
		state.reason = null;
		state.effortUnsupported = false;
		state.revert.nullify();
		if (notify)
			publish(tid);
	}

	private void showRefusal(int tid, const TaskData* task, TaskSessionRunner.SessionBinding* binding,
		ModelSpec running, string reason, bool effortUnsupported = false,
		bool notify = true, bool force = false)
	{
		auto state = &binding.liveModel;
		auto live = cast(LiveSwitchSession) binding.session;
		auto revert = revertFor(task, state.appliedOverrides, running, driverSupportsEffort(binding.agent.driver), live);
		if (!force && state.phase == LiveModelStatus.refused && state.reason == reason
			&& state.effortUnsupported == effortUnsupported && state.revert == revert)
			return;
		state.phase = LiveModelStatus.refused;
		state.reason = reason;
		state.effortUnsupported = effortUnsupported;
		state.revert = revert;
		if (notify)
			publish(tid);
	}

	private static ModelSpec canonicalDesired(LiveSwitchSession live, ModelSpec desired)
	{
		return live is null ? desired : live.canonicalDesired(desired);
	}

	private static bool wasSelected(LiveSwitchSession live, Nullable!ModelSpec recorded, ModelSpec canonical)
	{
		return !recorded.isNull && canonicalDesired(live, recorded.get) == canonical;
	}


	private Nullable!TaskOverrides revertFor(const TaskData* task, TaskOverrides appliedOverrides, ModelSpec running, bool supportsEffort, LiveSwitchSession live)
	{
		TaskOverrides saved = task.overrides;
		auto previouslyApplied = saved;
		previouslyApplied.model_class = appliedOverrides.model_class;
		previouslyApplied.effort = appliedOverrides.effort;
		auto effortOnly = saved;
		effortOnly.effort = running.effort.length ? nullable(running.effort) : Nullable!string.init;
		auto pinned = effortOnly;
		auto concreteModel = canonicalDesired(live, running).model;
		pinned.model_class = concreteModel.length ? nullable(concreteModel) : Nullable!string.init;
		auto candidates = [previouslyApplied, effortOnly];
		if (supportsEffort && !running.effort.length)
		{
			auto cleared = effortOnly;
			cleared.effort = "";
			candidates ~= cleared;
		}
		candidates ~= pinned;
		if (supportsEffort && !running.effort.length)
		{
			pinned.effort = "";
			candidates ~= pinned;
		}
		foreach (candidate; candidates)
		{
			if (!supportsEffort || (!candidate.effort.isNull && candidate.effort.get is null))
				candidate.effort.nullify();
			if (!candidate.model_class.isNull && candidate.model_class.get is null)
				candidate.model_class.nullify();
			try
			{
				if (satisfies(live, settings.desiredModel(task, candidate), running) && settings.canOfferLiveOverrides(task, candidate))
					return nullable(candidate);
			}
			catch (Exception)
			{
				// Reload can invalidate a previously applied model or effort.
			}
		}
		return Nullable!TaskOverrides.init;
	}
}
