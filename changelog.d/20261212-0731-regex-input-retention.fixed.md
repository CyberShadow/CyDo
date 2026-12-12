Reduce backend memory retention after processing large inputs

Regular expression checks no longer keep the last input buffer alive in a matcher cache. This reduces retained memory after processing large agent transcripts, command output, and files.
