`cydo` commands exit with status 2 on usage errors

A missing, excess, unparsable, conflicting or out-of-range argument to any `cydo` command now exits 2 instead of 1. Operational failures keep their exit status.
