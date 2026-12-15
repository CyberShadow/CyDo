Release memory from dequeued task, session, and image-conversion entries

Dequeuing entries from internal task wake queues, agent session queues, and the HEIC converter queue previously left references in the backing array until reallocation, keeping large message payloads and uploaded image bytes alive after sends completed. Dequeued slots are now cleared immediately so memory is freed sooner.
