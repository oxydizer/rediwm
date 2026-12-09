# Files search navigation

Start from master in the dedicated feature worktree. The existing per-tab Back
and Forward stacks remain the only navigation history.

## Search history and restoration

- Extend the owned history view with optional search intent. The entry's
  directory is the search root. Store the query and scope with the visibility
  state, and reuse the view's full-path selection, focus, anchor and scroll.
- Capture the view at navigation boundaries. Build a replacement before
  installing it so allocation failure cannot publish a partial view. Allow a
  search and a directory at the same path to occupy distinct entries. Bound the
  stacks and free views on eviction, forward truncation, tab close and shutdown.
- Restore the field and an override for the saved scope in the current window.
  Leave the shared search-scope preference alone during history traversal.
  Start a fresh listing and invalidate the old recursive worker generation.
  History owns no listings, arenas or recursive results.
- Restore a current-folder view on the matching listing request. Restore a
  recursive view when the projected results can satisfy its full-path targets
  and scroll, or when traversal has ended. Resume paused traversal while the
  view still needs more results. Superseded navigation drops the pending
  restoration.

## Search result action

- Reuse the translated Open containing folder action. Use one eligibility
  predicate for menu construction and dispatch, and keep the existing Git View
  action and order.
- Copy the selected full path before moving within the current tab. Use its
  parent as the destination and let that history entry own the reveal path.
  Apply the existing deferred full-path selection to the destination listing
  on entry and on Forward, including hidden items.

## Qualification

Cover ownership, allocation failure, same-directory transitions, interruption
and progressive restoration in Files unit tests. Exercise the menu, selection,
Back and Forward in the headless Files integration harness. Run the Debug
build, Files tests and relevant headless integrations, plus the repository's
required ReleaseSafe build and general unit tests.
