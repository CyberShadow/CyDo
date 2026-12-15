Release memory from removed task, session, permission, and converter queue entries

Removing entries from internal task wake queues, permission prompt queues, history queues, agent session queues, and the HEIC converter queue previously left references in array backing blocks until reallocation, keeping large message payloads, tool inputs, process handles, and uploaded image bytes alive after operations completed. Vacated slots are now cleared immediately so memory is freed sooner.
