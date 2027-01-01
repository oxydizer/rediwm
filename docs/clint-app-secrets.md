# App Secrets in Clint

In a supervised primary desktop login, enable `secret_service_enabled = true` in
the services section of the RediWM configuration. The existing default for a
loaded configuration is enabled. Clint skips an absent or unreadable configuration,
nested sessions and non-primary logins. Disabling the setting retires the provider.
Optional `secret_service_login_unlock = true` enables one login-time attempt when
using the normal packaged Arch rediwm-dm password login and its optional PAM
adapter. The existing vault passphrase must match that login password. A wrong
or absent token, autologin, other sessions or providers, or any relay failure
leaves the vault locked. Login is independent. First use still requires manual
setup. Other PAM profiles retain manual unlock until qualified.

Use **Ctrl+Alt+Shift+U** on a direct keyboard (physical U position). Release the
modifiers before typing. On first use choose a vault passphrase of at least 12
UTF-8 bytes, press Enter, repeat it and press Enter. Later the shortcut unlocks
a locked vault or locks an open one. Escape cancels. A rejected attempt closes
the prompt. Invoke the shortcut again to retry. Losing the passphrase loses access.
An orphaned backup never triggers initialization.

Unlock before starting an app that searches immediately. Search cannot list
locked matches because the index is also encrypted. Clients may request Unlock
of an existing default collection and start its owner-bound prompt. Only the
local shortcut can create a vault. The editor uses Clint's masked keyboard
guard, with no paste, input method, reveal control or client password API.
The vault locks on session lock, sleep, seat disable and bus loss. Unlocking
the desktop does not unlock the vault.

## Scope and trust

Clint launches the unprivileged sibling `rediwm-secret-service`. It requires the
user-owned filesystem socket at `unix:path=$XDG_RUNTIME_DIR/bus` under a
private directory. It checks running and activatable names twice, never
queues or replaces another owner, and does not install a D-Bus activation file.
After another provider leaves, toggle the setting or start a new login.
The existing absolute user data directory must pass the ownership and
no-symlink checks. The private vault lives under `rediwm/app-secrets` there.

The unlocked collection is shared by applications of this user. Each method
requires a unique bus sender and a matching GetConnectionUnixUser reply from
the bus daemon. This includes sessionless item deletion and changes to labels
or attributes. Any such app can read, modify or delete unlocked items.
There are no per-app ACLs. Labels and lookup attributes are D-Bus metadata.
Never put passwords in them. Secret transfers require the requesting sender's
encrypted session. Plain transfer, extra collections, collection deletion and
alias changes are unsupported. A transport session may open while locked.
Locking retires sessions, and disconnected callers lose their keys and prompts.

The worker owns the bus connection, transport keys, Argon2 and vault I/O.
Clint passes a private Unix SEQPACKET endpoint as descriptor 3, sends only
bounded prompt frames and lifecycle commands, and clears the editor immediately
on submission. EOF retires the worker. There are at most 16 outstanding caller
checks with a 1 MiB frame limit each, subject to the locked-memory limit.
Install the two binaries together. The worker links libsodium, libcrypto and
libwayland-server and needs no public listener or D-Bus activation file.

## Disposable regression

As a non-root user with dbus-daemon, gdbus and secret-tool installed, run
`zig build test-secret-provider`. This runs the same provider against fresh
private session buses with a synthetic Python peer on descriptor 3. Use a private, trusted home directory for the temporary test tree. It does not test
physical keyboard routing, rendering, or a live login.
