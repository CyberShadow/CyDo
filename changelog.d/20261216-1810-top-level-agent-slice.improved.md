Place the per-instance agent slice at the top level of the user manager

CyDo now names its per-instance agent slice `cydo_<hash>.slice` instead of `cydo-<hash>.slice`, placing it directly under `-.slice` as a sibling of `app.slice` rather than nesting it under `cydo.slice`.

Update monitoring scripts to glob `cydo_*.slice` instead of `cydo-*.slice` or `cydo.slice`. For systemd drop-ins, use the concrete `cydo_<hash>.slice.d/` directory (the old `cydo-.slice.d/` prefix drop-in no longer applies).
