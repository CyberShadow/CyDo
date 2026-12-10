Sending a message to a Claude task with a long history no longer stalls

CyDo uses indexes to check for duplicate sends and Claude transcript UUID collisions. With history loaded, these checks skip rescanning old messages and rereading the existing transcript.
