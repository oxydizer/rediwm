#!/usr/bin/env python3
"""Run the workspace autosave and restart tests via the existing build target.

Workspace autosave no longer stores Canvas positions in a standalone TOML
file. The workspace suite tests the current snapshot contract: coalesced
workspace writes, matching clients across a restart, and user edits that
take priority over pending restore.
"""
from workspaces import blocked_autosave, persistence_controls


if __name__ == "__main__":
    blocked_autosave()
    persistence_controls()
