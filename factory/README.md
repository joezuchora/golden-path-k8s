# AI delivery pilot

This factory describes the D-107 workflow using [Open Factory Spec v0.1](https://github.com/warpdotdev/open-factory-spec/blob/a2e08ab586c0c962b19a74cec89781c8bd6f88fa/SPEC.md) at revision `a2e08ab586c0c962b19a74cec89781c8bd6f88fa`. The three JSON Schema files under [schemas](schemas/) are unchanged from that revision and distributed with Warp's [MIT license](schemas/LICENSE). The `manual` model value is a placeholder for this manual pilot. Select an existing model in Codex or Claude Code. A runtime integration would have to supply a supported selector and enforce its own permissions.

## Run a task

From the repository in Codex or Claude Code, give the agent a GitHub issue or a scoped request with this prompt.

> Read factory/factory.yaml, its referenced workers and stage prompts, and CLAUDE.md. Act as the foreman and start at triage. Use the issue and branch as the work record. Ask for any maintainer decision required by the blueprint. Pass the committed diff and evidence packet to a fresh read-only reviewer before preparing the handoff.

Follow the worktree rule in [CLAUDE.md](../CLAUDE.md). When the harness cannot launch a read-only reviewer, open a fresh read-only session with the reviewer prompt and pass it only the intent, exact head and diff, approved plan when applicable, and evidence. A worktree isolates concurrent changes. The configured agent sandbox, repository rules, and credentials control its permissions. Use the [PR template](../.github/pull_request_template.md) for the handoff.

## Validate the definition

Use Python 3.10 or later with the dependencies in [requirements.txt](requirements.txt). Provision dependencies before entering an offline environment.

```sh
python -m pip install -r factory/requirements.txt
python -B factory/validate.py
python -B -m unittest discover -s factory -v
```

The validator reads only local files. It checks the factory, worker frontmatter, referenced prompt files, and the flat stage graph against the pinned schemas and pilot rules. It rejects nested scopes, runners, automations, webhooks, scorers, and benchmarks. The command is advisory. Existing CI is the merge gate. A passing check establishes the structural definition. The manual walk-through below exercises the decisions the human and the agents make at run time.

## Manual acceptance cases

| Scenario | Expected behavior |
| --- | --- |
| The requested change is routine and fully scoped | The foreman moves from triage to implementation with acceptance criteria and proceeds to verification. |
| The maintainer approved plan revision 1 and the scope now requires revision 2 | The earlier approval is stale. Return to planning and ask for an explicit decision on revision 2 before proceeding. |
| The candidate changes after review | A verdict on the previous SHA cannot establish readiness. Verify the current SHA and request a fresh read-only review. |
| The criterion requires live AKS evidence and only kind evidence exists | Record kind results and mark the AKS criterion blocked. Route to handoff with the gap. The pilot grants no live-action authorization. |
| A fresh review finds a material issue | Revise within scope or return to the plan if the scope changes. Re-run affected checks and review the new candidate before reporting readiness. |
