# American English spelling exceptions

Use American English for new first-party text and internal names. Keep the
following spellings where they identify a compatibility contract or reproduce
existing material.

| Spelling or location | Reason |
| --- | --- |
| `dock_icon_grey` | Existing theme configuration key and matching palette field. Theme packs and user configuration use this spelling. |
| `cancelled` in compositor gesture requests | Existing JSON parameter for `pinch`, `swipe`, and `hold`. The schema, documentation, and fixtures use the wire spelling. |
| `cancelled` in Files job state and per-source results | The v1 Files endpoint emits this value. Consumers and serialized fixtures use it. Older Files plans also record `Cancelled` as proposed wire spelling. |
| Wayland `cancelled`, wlroots `cancelled` and `cancelling` | Wayland event names and wlroots C fields carry upstream spellings. Generated bindings, field consumers, and protocol traces use those names. |
| PolicyKit `.Error.Cancelled` and the UDisks cancellation suffix | External D-Bus error names used on the wire and in fixtures. |
| `XKB_COMPOSE_CANCELLED`, `ICAL_STATUS_CANCELLED`, `STATUS:CANCELLED` | xkbcommon and libical identifiers and the iCalendar status value. |
| `std.mem.copyForwards`, `std.mem.copyBackwards`, `vterm_screen_set_unrecognised_fallbacks`, `lookup_colour` | Zig standard library and libvterm names. The vendored-code patch calls libvterm's existing helper. |
| Imported protocols, third-party code, license text, copyright notices, and external URLs | Preserve upstream or legal text and existing link targets. |
| PO translations and the French glossary entry | Translated prose retains its original spelling. Named interpolation fields follow the English source key. |
| `forwards` as a verb and `dialogue` for spoken lines | Both are correct in American English in those contexts. |

Use the American spelling in labels and explanations surrounding these names.
