{% if reason == "met" %}The condition you were waiting for is met: {{description}}
{%- else %}Your wait timed out before the condition was met: {{description}}{% endif %}

Waited {{elapsed}}{% if blocking %} for:{% else %} over {{checks}} check(s) of:{% endif %}
{{command_block}}
{% if output %}Last check ({{exit}}):
{{output_block}}{% endif %}