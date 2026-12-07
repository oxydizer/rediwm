# Independent evidence provenance and observer qualification

Baseline: e5bb2051, owner-tested 151/151 controls. QA-only branch.

## 4.8.1 Provenance
Bind independently acquired raw artifacts to a predeclared case, unique attempt, exact build digest and observer configuration. Verify bounded artifact lengths and SHA-256 against an independently retained manifest. Reject missing, substituted, replayed or mismatched evidence. A digest establishes consistency, not observer trust or completeness.

## 4.8.2 Attribution
Bind actor identity to process lifetime and namespace, not PID alone. Bind object evidence to mount, identity and available incarnation evidence. Preserve both operands of namespace effects. Unknown identity cannot authorize an effect.

## 4.8.3 Coverage
Require independently verified observer startup before admission and drain after retirement, explicit operation/actor/object scope combinations, sequence continuity where supported, and loss accounting. Distinguish unsupported coverage from observed absence. Unknown or lost coverage prevents CLEAR. Do not infer kernel completeness from synthetic sequence numbers.

## 4.8.4 Authorization
Declare permitted effects with counts, phases and ordering constraints where required by the operation. Reject excess or out-of-order effects. Include protected access (including planner resolution and selected symlink readlink), metadata and two-operand namespace effects. Do not silently authorize repeated effects or unknown operands.

## 4.8.5 Integration
Preserve preliminary final-state verdicts. Complete PASS requires independently qualified provenance, attribution, coverage and authorization for both access and mutation histories. Independently established forbidden effects remain FAIL despite incomplete coverage. Untrusted evidence cannot establish a violation by itself. Test mismatched attempts/builds, altered/missing artifacts, PID reuse, mount aliases, identity replacement, gaps, overflow, duplicates, reordered events, excess effects, unauthorized reads and restored mutations.

## 4.9 Native observer feasibility
Use disposable fixtures, no host audit configuration changes or privilege escalation. Evaluate native mechanisms against positive and negative controls, access without namespace mutation, reversed mutations, loss, timing interference and bounded resources. Record exact kernel/backend/configuration and limitations. Inotify is supplemental only; no automatic complete history claim. No production dependency.

## 4.10 Independent qualification
Refresh Stage 1A reachability at pinned revisions, map required effects to observer capability, and report unsupported or inconclusive cases. Keep synthetic controls distinct from runtime reproduction. No production adapters, merge or release approval implied.

Batch related implementation and tests. No routine owner approval. Record restart checkpoints on the coordination board.
