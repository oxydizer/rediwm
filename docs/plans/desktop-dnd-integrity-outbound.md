# Desktop DnD outbound baseline qualification

Harness checkpoint: e9ef8af96550d8a6372066320664bbfccc778e62. Production code unchanged by harness correction.

Earlier outbound attempts were inconclusive: coordinates (1100,300) hit empty desktop, and the gesture did not honor App.tick's 150 ms hold threshold. No Wayland data offers or Files jobs were observed. Corrected gesture uses 250 ms hold, intermediate motion and settling, and screenshot evidence. Verified fixture center (1230,48), destination (600,400).

| Case | Evidence directory | Result |
|---|---|---|
| desktop-move | /tmp/rediwm-dnd-ucophza3 | PASS; source absent, destination regular 32-byte file |
| desktop-copy | /tmp/rediwm-dnd-i0dormh7 | PASS; both source and destination regular 32-byte files |

Both cases passed the runner's completed/retired job and manifest assertions. SHA-256: `88e4a45bd2ea9013a6a34ffb7cbb5d84c661917bf27809e00b5c818221ab2168`.

Evidence is retained on the operator's machine; results are based on operator-reported command output. Copy inode independence has not yet been checked. The two inbound baseline cases remain confirmed failures (implicit symlinks). No observed ordinary-file data loss. Next: strengthen copy oracle and extend modifier, multi-selection, cancellation and conflict coverage. No production fixes in this branch.
