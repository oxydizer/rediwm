# Original Desktop DnD incident — clarification

User follow-up: the original file was not deleted. Desktop created a symbolic link; lack of an ordinary Desktop Properties window prevented verification of file size and caused confusion.

This supersedes the unresolved ordinary source disappearance investigation in desktop-dnd-integrity-findings.md and the original plan. The reported incident is incorrect transfer semantics, not observed data loss. This is consistent with the baseline symlink execution path. No independent live reproduction has been performed by this audit.

Retain source existence, lstat, content hashes and terminal outcome assertions. Continue auditing premature completion, archive staging cleanup, modifier negotiation, failure and cancellation independently. Do not characterize potential staging races as observed data loss. No production changes.
