# Files search filters

Status: design plan. Implement in RediWM Files first. Leave Start and Launcher unchanged until the Files behavior is qualified.

## Goal

Find files by name, modified time, location, or size without slowing ordinary name search. A name is optional when a filter is active. For example, search Downloads for files modified in the last seven days and at least 1 GiB, with nothing typed in the name field.

## Search toolbar

In search mode, lay out the controls inside the field from left to right:

1. **Magnifier and chevron.** Keep the current search scope behavior. Use the same inset for drawing and hit testing. Keep the hover background inside the field so it cannot paint over the themed focus rim.
2. **Name field.** Give it the flexible space and protect a usable text area at narrow widths.
3. **Active filter chips.** Use icons at all widths: a calendar for Modified, a folder for Location, and a scale for Size. When a new filter is applied, insert its chip immediately to the left of the funnel. Older chips move left. Editing an existing chip does not reorder it.
4. **Funnel.** Keep it anchored on the right with the tooltip **Add search filter**. It opens the type picker. The separate toolbar plus keeps its existing action and position.

Click a chip to edit it in an anchored popup. Show the full filter name and value on hover and provide the same information for keyboard focus and accessible labels. Middle-click or Delete on a focused chip removes it. Show a small × when space allows. Hide × before shrinking icon targets or crowding out the name field. If the minimum chip widths do not fit, let them wrap below the field with the funnel still anchored. Put **Remove filter** in the editor so that removing a chip does not require middle-click.

The editor works on a draft value. **Apply** commits one change and starts the new search. **Cancel** or Escape discards only the draft and returns focus to the control that opened it. Each filter type has one chip. Selecting an already active type opens its editor instead of creating a duplicate.

## Filter behavior

| Filter | First version |
| --- | --- |
| Modified | Use file modification time. Offer quick ranges such as Last 7 days and a custom date range. Do not infer creation time. |
| Location | Choose one folder as the search root without navigating the file pane. Keep the existing Current folder / Include subfolders scope control; the chip changes the root, not the recursion setting. |
| Size | Compare logical file size with At least, At most, or Between. Use bytes internally and explicit units in the editor. Match regular files only; do not calculate directory sizes. |

A result must satisfy the name query, if present, and every active filter. A Location chip stays pinned during that search. Without it, the search follows the folder being viewed. Show the effective scope even when there are no matches. Removing the last chip with an empty name restores the folder view.

Suggested implementation defaults: use inclusive byte bounds for size; for date pickers, use local dates and include the entire last selected day. Resolve relative date bounds when starting a search. Confirm the exact preset cutoffs in tests. A file whose required metadata cannot be read is not a match. Distinguish partial results from a complete search with zero matches.

First version scope: ordinary filesystem folders in Files. Do not extend the scope to archive contents, Recent, chooser sessions, or other special views until each has a matching data and permission contract. Keep existing hidden-file, link, and traversal rules. Do not introduce an implicit whole-system search.

## Status bar

Keep the media player and its track information on the left. Keep Terminal fixed at the far right. Use one right-aligned count slot immediately before Terminal:

- Browsing: `12 items | Terminal`.
- Searching: `Downloads · Last 7 days · ≥ 1 GiB | 12 matches | Terminal`.

Place the criteria to the left of the count. When space is tight, replace criteria text with icons and full-value tooltips. Hide that duplicate group if the icons still do not fit; the toolbar chips remain available. Do not move or cover the media controls, count, or Terminal to preserve the duplicate. Keep `0 matches` visible and make running or partial results identifiable so the count does not imply that the search is complete.

## Search implementation

- Keep the existing current-folder and recursive name-only paths when chips are absent. Do not add metadata reads, new worker requests, or changes to ranking for the ordinary name query.
- A Location-only search resolves a different root and can still use name or directory discovery without requesting date or size. Request metadata only when a filter needs it.
- Reuse the Files discovery workers and their result delivery. Apply a name test before reading metadata where possible. Keep filesystem work off the UI thread and reuse metadata already available for the same candidate when safe.
- Pass a typed search intent: name, resolved root, scope, hidden-file policy, and committed filters. Include these in request identity. The current Files entry point in [app_search.zig](../../src/files/app_search.zig) requires a nonempty name for recursive search; extend that gate for an active filter without relaxing the existing special-view checks.
- Start a new generation when the search intent changes. Cancel the old request and reject late results after edits, chip removal, scope or folder changes, and window close. Keep the existing limits on queued work and results. Report truncation instead of suggesting that the visible count is the full result set.
- Keep the presentation separate from the request and result types. Files owns the first UI. Plan for Start and Launcher to use the same search service later, as a third **Files** mode. A leading `?` enters that mode and does not become part of the name query. Decide the desktop mode's starting scope explicitly before adding it.

## Implementation order and qualification

1. **Search intent and workers.** Add typed filters and test empty names, combined filters, scope, date boundaries, byte units, unavailable metadata, and old-generation rejection. Compare name-only search against the unchanged base and verify that it does no extra metadata work.
2. **Toolbar and editors.** Add the funnel, chips, layout, and input routing. Test add, edit, Cancel, Escape, middle-click, Delete, and ×. At narrow widths check focus order, chip wrapping, text space, and that the magnifier hover never covers the rim.
3. **Status bar and integration.** Reuse the count slot. Test both browsing and search at wide and narrow sizes, with the media player playing and paused. Verify Terminal keeps its position and hit target. Check filter-only results, zero results, pending results, and repeated filter changes during a scan.
4. **Files qualification first.** Run `zig build test-files` and the existing Files search and media checks. Add an end-to-end test for the filter workflow. Verify the layout on a real Files window at normal and fractional scale before any Start or Launcher consumer work begins.
