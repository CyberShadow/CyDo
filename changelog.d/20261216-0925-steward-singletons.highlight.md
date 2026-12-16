Stewards can be defined as singletons with a declared domain

You can now define domain stewards as singletons by setting `steward_domain` on a singleton using the shipped `steward` task type and `prompts/steward.md`, and listing the task types that should consult it in `offered_to`:

```yaml
singletons:
  docs_steward:
    task_type: steward
    prompt_template: prompts/steward.md
    title: Documentation steward
    offered_to: [plan_mode, oversee]
    steward_domain: |
      User-facing documentation: README, docs/, config template comments, and
      changelog fragments. Consult on changes that add or alter user-visible
      behaviour, configuration, or CLI.
```

With `offered_to: [plan_mode, oversee]`, `plan_mode` consults stewards before presenting a plan to the user, and `oversee` consults them on commits after review and verify pass. Stewards answer with `approve`, `approve with follow-ups`, or `request changes`, can contribute domain commits (`base..tip`) for the requester to cherry-pick right away, and can land standalone domain upkeep through `integrator`.
