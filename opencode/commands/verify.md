---
description: Have the advisor check the current work against source documents (give paths to the spec, plan, tracked issue or notes)
agent: advisor
subagent: true
---

Check the work in this repository against its source documents and report every requirement or finding as met, not met or can't verify, with evidence.

For a tracked issue the user gives its id: the repository root is this project's, and the acting identity is the one configured for it in the tracker adapter unless the user names another.

Source documents and focus named by the user (if none, find the governing documents yourself): $ARGUMENTS

The deliverable is the current state of the repository, including uncommitted changes. Run the commands a claim needs yourself (tests, scripts, reproductions), without changing anything; only if one is refused or needs something you do not have, name the exact command so it can be run and its output sent back to you.
