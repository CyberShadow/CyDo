Packaged builds keep assertions and report errors with stack traces

The Nix package and the release tarball are now optimized builds that keep CyDo's assertions and bounds checks, which they previously compiled out. A fault stops CyDo with an error instead of letting it continue with inconsistent state. Uncaught errors are now reported with their stack trace, as development builds already did, instead of only their message; the Nix package's traces include file and line numbers.
