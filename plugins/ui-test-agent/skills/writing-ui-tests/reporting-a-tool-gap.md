# Reporting a tool gap

When a flow or generated test hits something amoo, moqserver or ui-test-agent should do, the app's
agent sends it to ui-test-agent as one self-contained item. ui-test-agent reproduces it, routes it
to the tool's owner in generic words, and answers with a verdict.

## The item

```json
{
  "id": "<the sender's own id>",
  "kind": "defect | gap | question | retraction",
  "title": "…",
  "layer_guess": "amoo | moqserver | ui-test-agent | app",
  "evidence_level": "reproduced-clean | reproduced-modified | observed-once | inferred",
  "versions": { "amoo": "<commit>", "ui_test_agent": "<commit>", "moqserver": "<commit>",
                "toolchain": "<Xcode or AGP>", "os": "…" },
  "inputs": { "flow": "<generic copy>", "resolved_context": "<as the tool printed it>",
              "config": "<generic excerpt>", "modified": [] },
  "commands": ["<exact command lines, in order>"],
  "expected": "…",
  "actual": "…",
  "excerpt": "<at most 40 lines of tool output or generated code>",
  "example_repro": "<a path in ui-test-agent's examples/, or null>",
  "impact": { "hand_edits": 0, "category": "selectors", "blocks": "generation | run | none" },
  "acceptance": "<what would let the sender close it>"
}
```

Up to ten lines of prose may go with it. Names, ids, hosts and data in it are fictional or generic:
the item travels to repos that know nothing about the app.

## Before sending

1. The inputs are the checked-in files. If one was edited to probe, `inputs.modified` holds the edit,
   the level is `reproduced-modified`, and the item goes as a `question`, not a `defect`.
2. It was reproduced twice, from a fresh output directory, with the commands in the item.
3. The context is what the tool printed, not a file you believe it read.
4. Versions come from the tools (`--version`, `git rev-parse`), not from memory.
5. The tool's documented non-goals and known issues were searched.
6. Where possible, the same failure is shown on ui-test-agent's example app.

A wrong item is withdrawn with a `retraction` that cites its id and says which line above was
missed. Retractions are expected; silent corrections are not.

## What comes back

One verdict per item: `accepted`, `declined` (with the reason), or `needs-info`, then the owner it
went to, and the commit once it lands. Keep a ledger of your items; close one only after rerunning
its commands on the version that fixed it.
