{% if reason == "met" %}The condition you were waiting for is met: {{description}}
{%- elif reason == "timeout" %}Your wait timed out before the condition was met: {{description}}
{%- else %}Your wait was cancelled because an incoming message arrived before the condition was met: {{description}}
Call WaitUntil again if you still need to wait.{% endif %}

Waited {{elapsed}} over {{checks}} check(s) of:
{{command_block}}
{% if output %}Last check ({{exit}}):
{{output_block}}{% endif %}