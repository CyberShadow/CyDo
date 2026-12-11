module cydo.domain.tasks.visible_turn_anchors_test;

version (unittest):

import cydo.domain.tasks.model : VisibleTurnAnchors;

@("Visible anchor registration updates an existing sequence in place")
unittest
{
	VisibleTurnAnchors anchors;
	anchors.registerVisibleTurnAnchor(30, true, false, "original", "old-checkpoint", false);
	anchors.registerVisibleTurnAnchor(10, true, false, "later", null, true);
	anchors.registerVisibleTurnAnchor(30, true, true, "updated", "new-checkpoint", true);

	assert(anchors.length == 2);
	assert(anchors.pendingVisibleTurnSeqs() == [30, 10]);
	assert(anchors.resolvedVisibleAnchors().length == 0);
	assert(anchors.checkpointUuidForAnchor("original") is null);

	anchors.registerVisibleTurnAnchor(30, true, true, "updated", "new-checkpoint", false);
	assert(anchors.length == 2);
	assert(anchors.pendingVisibleTurnSeqs() == [10]);
	assert(anchors.resolvedVisibleAnchors() == ["updated"]);
	assert(anchors.checkpointUuidForAnchor("updated") == "new-checkpoint");
}

@("Resolving a visible anchor clears pending state and reports whether anything changed")
unittest
{
	VisibleTurnAnchors anchors;
	anchors.registerVisibleTurnAnchor(7, true, false, "enqueue-7", "checkpoint", true);

	assert(!anchors.resolveVisibleTurnAnchor(99, "missing"));
	assert(anchors.resolveVisibleTurnAnchor(7, "enqueue-7"));
	assert(!anchors.resolveVisibleTurnAnchor(7, "enqueue-7"));
	assert(anchors.pendingVisibleTurnSeqs().length == 0);
	assert(anchors.resolvedEnqueueAnchors() == ["enqueue-7"]);
	assert(anchors.checkpointUuidForAnchor("enqueue-7") == "checkpoint");

	assert(anchors.resolveVisibleTurnAnchor(7, "saved"));
	assert(anchors.checkpointUuidForAnchor("enqueue-7") is null);
	assert(anchors.checkpointUuidForAnchor("saved") == "checkpoint");
	assert(anchors.resolvedEnqueueAnchors().length == 0);
	assert(anchors.length == 1);
}

@("Checkpoint lookup uses the first eligible registration in insertion order")
unittest
{
	VisibleTurnAnchors anchors;
	anchors.registerVisibleTurnAnchor(50, true, false, "shared", "pending-checkpoint", true);
	anchors.registerVisibleTurnAnchor(40, true, false, "shared", "", false);
	anchors.registerVisibleTurnAnchor(30, true, false, "shared", "first-checkpoint", false);
	anchors.registerVisibleTurnAnchor(10, true, false, "shared", "second-checkpoint", false);
	anchors.registerVisibleTurnAnchor(20, true, false, "", "empty-anchor-checkpoint", false);

	assert(anchors.checkpointUuidForAnchor("") is null);
	assert(anchors.checkpointUuidForAnchor("shared") == "first-checkpoint");

	anchors.registerVisibleTurnAnchor(30, true, false, "shared", null, false);
	assert(anchors.checkpointUuidForAnchor("shared") == "second-checkpoint");

	assert(anchors.resolveVisibleTurnAnchor(50, "shared"));
	assert(anchors.checkpointUuidForAnchor("shared") == "pending-checkpoint");
}

@("Resolved visible anchors deduplicate in insertion order and enqueue anchors retain duplicates")
unittest
{
	VisibleTurnAnchors anchors;
	anchors.registerVisibleTurnAnchor(60, true, false, "enqueue-b", null, true);
	anchors.registerVisibleTurnAnchor(50, true, false, "enqueue-a", null, false);
	anchors.registerVisibleTurnAnchor(40, true, false, "", null, false);
	anchors.registerVisibleTurnAnchor(30, true, false, "enqueue-b", null, false);
	anchors.registerVisibleTurnAnchor(20, true, false, "enqueue-a", null, false);
	anchors.registerVisibleTurnAnchor(10, true, false, "enqueue-", null, false);

	assert(anchors.resolvedVisibleAnchors() == ["enqueue-a", "enqueue-b", "enqueue-"]);
	assert(anchors.resolvedEnqueueAnchors() == ["enqueue-a", "enqueue-b", "enqueue-a"]);

	assert(anchors.resolveVisibleTurnAnchor(60, "enqueue-b"));
	assert(anchors.resolvedVisibleAnchors() == ["enqueue-b", "enqueue-a", "enqueue-"]);
	assert(anchors.resolvedEnqueueAnchors() == ["enqueue-b", "enqueue-a", "enqueue-b", "enqueue-a"]);
}

@("Reset clears visible anchors and allows sequences to be reused in fresh order")
unittest
{
	VisibleTurnAnchors anchors;
	anchors.registerVisibleTurnAnchor(9, true, false, "enqueue-old", "old-checkpoint", false);
	anchors.registerVisibleTurnAnchor(3, true, false, "pending", null, true);
	anchors.reset();

	assert(anchors.length == 0);
	assert(anchors.pendingVisibleTurnSeqs().length == 0);
	assert(anchors.resolvedVisibleAnchors().length == 0);
	assert(anchors.resolvedEnqueueAnchors().length == 0);
	assert(anchors.checkpointUuidForAnchor("enqueue-old") is null);
	assert(!anchors.resolveVisibleTurnAnchor(3, "pending"));

	anchors.registerVisibleTurnAnchor(3, true, false, "first", null, false);
	anchors.registerVisibleTurnAnchor(9, true, false, "second", null, false);
	assert(anchors.length == 2);
	assert(anchors.resolvedVisibleAnchors() == ["first", "second"]);
}
