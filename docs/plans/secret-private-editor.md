# Private editor process fixture

Run `zig build test-secret-private-editor` as an unprivileged user, then
repeat with `-Doptimize=ReleaseSafe`. The Nix unit-tests derivation runs both.
The executable has no install step. Only the Python fixture selects its
two synthetic roles. Neither opens a display, listener, service or store.

## Custody and lifetime

The mock host creates a fresh anonymous pipe and Unix stream socketpair for
each attempt. It executes the worker with only the pipe reader and the editor
with only the pipe writer and one endpoint of the socketpair beyond stdio.
The host drops both pipe ends and the editor endpoint before sending events.
An unrelated inheritable descriptor must reach EOF in the parent while both
children are still running. Roles validate access and descriptor types, restore
close-on-exec, deny dumps and set no-new-privileges. The peer UID is a sanity
check. Possession of fresh endpoints is the fixture capability. Mode and
generation are non-secret routing metadata. They cannot establish trust by
themselves. An arbitrary same-user caller can create its own synthetic pair.

Each input packet is a little-endian u16 serial starting at 1 followed by a
u16 key press. The only accepted codes are 16–25 (the fixed synthetic QWERTY
row), 14 (backspace), 15 (advance to setup confirmation), 1 (cancel) and
28 (submit). There is no input string, IME, clipboard, accessibility, reveal
or inspection operation. The host receives three bytes giving the field
and two counts capped at 24. The terminal packet (2,0,0) means that local
input ended. It does **not** indicate successful delivery or authentication.

Submission requires a complete Enter packet followed by host write-half EOF.
Any trailing byte invalidates the attempt. The editor validates setup
confirmation, encodes one locked frame and writes it directly to the worker.
The worker requires exact mode and generation, EOF, a known synthetic value
and rejection of a second read. It checks for zero submitted bytes on aborted
attempts. Only exit status is returned. An editor exit of zero means its
frame write completed, not that the worker accepted the generation or
validated any secret. A missing reader or broken pipe fails the editor.
The stale-generation fixture deliberately observes editor exit zero and
worker exit four; the worker's rejection fails the attempt. There is no
acceptance acknowledgement from worker to editor.

The editor uses the existing page-locked allocator and local input fields.
It wipes the packet after each event and checks zeroing of owned storage
during normal and error unwinding. Tests force memory-lock refusal both at
startup and after entry. They inspect metadata, child output, descriptor
closure and process status. They cannot inspect freed pages or prove cleanup
on an uncatchable kill. The synthetic key stream itself encodes sensitive
information in a future real implementation. Never log it.

## Remaining gates

No real user input is accepted for qualification. The fixture host already
knows the synthetic sequence. Production requires trusted seat provenance,
exclusive focus, capture exclusion, and an independently authorized worker
that owns independently bounded ticket expiry and revocation at final
acceptance across races, including EOF and store validation. The current
worker's blocking readReady is bounded only by the disposable test host's
communicate/kill lifetime. The editor's deadline starts after locked
allocation and before polling, and is not a worker acceptance deadline
or a fresh check after final EOF. A host disconnect after its last reply
cannot retract a pipe write. Never take helper exit,
a matching UID or the fixed test sequence as vault authentication. The
existing vault controller must still enforce setup versus unlock and
actual store validation. This fixture does not enable Signal or libsecret.
