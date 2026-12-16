Singletons can be offered to a list of task types

A singleton's `offered_to` field now accepts a non-empty YAML list of task type names in addition to `interactive` and `all`. A singleton with a list is offered exclusively to those task types, whether they are interactive or autonomous, and an overlay value replaces the inherited `offered_to` outright.

```yaml
singletons:
  review_desk:
    task_type: review_desk_role
    prompt_template: prompts/blank.md
    title: Review desk
    offered_to: [plan_mode, oversee]
    description: Reviews plans and commits.
```
