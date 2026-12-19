Reduce server memory use for long Claude conversations

CyDo can release temporary transcript reads sooner when it publishes context during resume, undo, or session exit. Each published context entry keeps only the source bytes it needs.
