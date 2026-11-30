Load values from files into a sandbox environment

In `sandbox.env`, use `read_file` with an absolute or tilde-prefixed path to load values such as credentials. Pipe the result through `trim` to strip surrounding whitespace.

If a template prevents agent launch, CyDo identifies the affected environment variable and shows the original error.

Commits: ec78c921 54a3d9c4
