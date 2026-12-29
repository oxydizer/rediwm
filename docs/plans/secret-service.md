# RediWM app secrets, SSH keys, and certificates

RediWM should have one Settings home for keys and credentials. The features
behind it have separate owners and lifetimes:

- **App secrets:** RediWM's own unprivileged session daemon implements the
  [freedesktop Secret Service API](https://specifications.freedesktop.org/secret-service/latest/).
  It runs outside the compositor, greeter, and privileged account helper.
- **SSH:** Extend the existing Keys & Certificates page to show and manage
  the user's OpenSSH agent. Respect a valid inherited `SSH_AUTH_SOCK`.
  If there is no agent, starting OpenSSH's agent should be an explicit
  session choice. Leave private keys in `~/.ssh`. Confirm a GitHub SSH
  operation through the existing agent, rather than moving keys to a vault.
- **Certificates and trust:** Continue the existing
  [Keys & Certificates plan](keys-certificates.md). Inventory first. Do not
  conflate viewing certificates with automatically modifying trust stores
  or with providing a PKCS#11 module.

## Milestone 1: Synthetic protocol fixture

The fixture uses a private session bus supplied by the test. It claims only
`org.rediwm.SecretService.Fixture`; it does not install a service, claim
`org.freedesktop.secrets`, load a user's vault, or write credentials. The
in-memory model supports a default alias, collection item creation/replacement,
attribute searches, session owner checks, disconnect retirement, and batched
retrieval. The `plain` transport is for this synthetic fixture only; do not
enable it as a fallback in the shipping daemon. Unit tests exercise encoded
D-Bus requests; the private-bus smoke checks method dispatch and session cleanup.
On a host with `secret-tool`, `zig build test-secret-service-libsecret` also
checks lookup of a missing item, store, exact lookup, and replacement via
libsecret. It uses only the fixture bus and fixture name, not the real keyring.

## Vault encryption default

The local vault has no public-key exchange. Give each vault a random 256-bit
data key and seal its records with [libsodium's XChaCha20-Poly1305](https://libsodium.gitbook.io/doc/secret-key_cryptography/aead/chacha20-poly1305/xchacha20-poly1305_construction).
Use versioned authenticated metadata and fresh nonces from the library.
Wrap the data key with a key derived from the vault passphrase using
[Argon2id](https://libsodium.gitbook.io/doc/password_hashing/default_phf),
with a random salt and explicit, bounded parameters. Qualify the cost on the
slowest supported device; do not quietly lower it or fall back to plaintext.
The passphrase remains part of the protection. The vault format must reject
unsupported versions and failed authentication without writing changes.

This is an at-rest requirement, not a claim that the legacy Secret Service
transport is post-quantum. Do not change that wire protocol silently or use
the synthetic fixture's plain transfer with live data. If we later add
remote sharing, decide and qualify its key establishment separately.

### Envelope v1 boundary

The draft codec has two layers: a password-wrapped vault key and an encrypted
snapshot. The header includes the version, random salt, wrapping nonce, and
wrapped key. The snapshot binds that header and uses a fresh nonce on every
seal. V1 fixes Argon2id v1.3 at 3 operations and 64 MiB, with no options
taken from the file. Keys and unlocked snapshots use RediWM's locked,
zeroing allocator. No unlocked key is returned until both authentication
checks succeed. The draft caps a snapshot at 1 MiB and accepts no empty
passphrase.

`zig build test-secret-vault` needs libsodium. It qualifies only this codec;
the installed desktop still has no libsodium dependency, vault files, or
PAM integration. Before writing real vaults, qualify the KDF on the least
capable supported host and repeat atomic publish, backup and recovery, and
concurrent-save checks on supported filesystems. This envelope authenticates its bytes;
it does not by itself detect replacement with a previous valid snapshot.

### Atomic persistence boundary

The storage layer accepts an already opened private directory. Each save
takes an advisory lock and compares the current ciphertext with the snapshot
the writer authenticated at open. If it differs, the writer must reopen
rather than overwriting another process's changes. The previous snapshot
and new snapshot are staged in the same directory; files are synced before
publication and the directory is synced after each change. Files and lock
paths must be private, singly linked, owned regular files.

A corrupt primary never silently falls back to the previous snapshot. The
recovery API reads and authenticates the previous snapshot without promoting
it. Recovery UI and real service wiring are not part of this layer. If
publication succeeds but syncing the directory fails, durability is uncertain
and the caller must reopen before any retry.

## Shipping gates

1. **Interoperability in isolation.** Use a dedicated user daemon and reusable
   transport where appropriate. Implement only the required standardized
   interfaces. Use established libraries for protocol protection and storage,
   not new cryptography. Check an actual libsecret store/lookup and an
   Electron test profile on an isolated bus. Confirm that locked/missing
   stores fail cleanly and never create a substitute plaintext key. Remove
   connection-owned state on disconnect; never put secrets in logs,
   generic compositor IPC, argv, or the environment.
2. **Storage and prompt.** Add durable encrypted storage, atomic private
   writes, locking, restart/round-trip tests, and a dedicated vault prompt.
   Test wrong-password, cancellation, and unavailable-provider behavior
   with synthetic data. Keep prompts out of the greeter and keep the
   compositor out of the secret path.
3. **Default-on fallback.** Once qualified and installed, RediWM's provider is
   enabled by default for normal user sessions. Do not start it if another
   provider owns or can activate the Secret Service name, or if the bus could
   not answer. Request the name without replacing or queueing; if another
   process wins the race, leave it alone. Enabling the service is not vault
   setup. Creating or unlocking the vault is a separate user action.
   Disabling the setting suppresses RediWM startup; do not stop another
   provider or erase or migrate any vault. Only the lifetime owner may stop
   an already-running RediWM daemon shared by sessions. Existing Signal
   profiles still need their original key.
4. **Login and sandboxed apps.** Qualify manual unlock first. Review a
   separate PAM opt-in with failure-safe login, multiple sessions, autologin,
   and password changes before installing any hook. Treat the Flatpak Secret
   portal as a distinct compatibility gate; do not grant blanket bus access.
5. **One Settings switch.** Put **Enable RediWM Secret Service** in
   **Control Center → Services** (default On), independent of systemd.
   Persist it under `[services]` in config.toml through the configuration
   worker. In **Keys & Certificates → App Secrets**, show provider status
   independently, and link to Services when startup is disabled. During
   development the switch only saves a startup preference; label it as such
   until a qualified daemon controller exists. It does not start or stop
   anything, including external providers. Status will distinguish another
   provider, checking/unavailable, not set up, locked, and unlocked. Use read-only queries directed to the bus daemon to discover
   providers without activating them. Opening this page does not open a
   Secret Service session or inspect any item. Setup and unlock launch a
   dedicated unprivileged prompt rather than placing a passphrase input in
   Control Center. Search and item management go in the standalone vault
   interface; Control Center never receives secret values. Keep agent
   management and certificate inventory separate from app-secrets storage.

Until these gates pass, do not use the fixture with real secrets or present it
as a replacement for the user's existing keyring.


## Vault-backed daemon boundary

The next noninstalled fixture claims only
`org.rediwm.SecretService.VaultFixture` on a disposable test bus. It starts
locked unless the test explicitly seeds or reopens a synthetic vault. The
service and collection paths expose the default alias, read-only collection
properties, exact attribute searches and collection locking. The worker owns
the actual encrypted `ItemStore`; no second in-memory item database is used.
All attributes and IDs are unavailable when locked: the draft reports IsLocked
rather than a false empty search. A malformed or empty lock request cannot
change the vault state.

No D-Bus passphrase input or secret transfer is implemented here: OpenSession,
GetSecrets, CreateItem and Unlock are refused. The shipping daemon still needs
encrypted owner-scoped sessions, the separate trusted prompt, change signals,
full properties/introspection and application compatibility tests. Do not
activate the shipping service name or add startup integration yet.

Qualification: `zig build test-secret-vault` exercises encoded requests and
the encrypted store. `zig build test-secret-vault-daemon-bus` checks the
noninstalled daemon on a fresh private bus with synthetic data, verifies
locked startup, reopening and locking, and refuses both plain and encrypted
session negotiation until transport is implemented.

### Session lifetime foundation

Before implementing key agreement, establish bounded session ownership.
The registry accepts only a validated unique D-Bus connection name and
a successfully negotiated key supplied by a future transport implementation.
Each key has its own locked, zeroed allocation. A session lookup or close
requires both the sender and the session ID; unknown and foreign IDs return
the same error. A client cannot create unlimited sessions. IDs are not
reused during the daemon lifetime, including after lock/unlock. The fixture
subscribes to bus-originated disconnect notifications before claiming its
private name. A disconnect retires the corresponding client's sessions;
collection lock and daemon teardown retire all sessions.

Only internal tests insert synthetic session keys. This increment does not
implement key agreement, expose session creation, or allow any secret
transfer. The standard compatibility algorithm is legacy transport
cryptography, not post-quantum authenticated encryption; the vault's
at-rest protection is separate. See the
[Secret Service transfer specification](https://specifications.freedesktop.org/secret-service/latest/transfer-secrets.html).

### Compatibility key agreement component

The next draft adds a noninstalled, independently tested key-negotiation
component using the OpenSSL 3 provider API for the protocol's fixed
1024-bit Diffie-Hellman group and HKDF-SHA256. It uses the protocol's
standard p/g parameters for key generation, checks the received public
value with the known subgroup order as well as the public range, and
uses the fixed-width shared value for derivation. A fresh private key is
generated for every negotiation. The shared value and derived session key
use locked allocations. OpenSSL owns its ephemeral private state and frees
it before returning the negotiated result; its internal allocations are
not claimed to be page-locked. Failure returns no session key and never
falls back to plaintext or changes the system's crypto policy.

Synthetic tests verify independent ephemeral peers agree, reject malformed
public inputs, and compare the derivation against the independent Zig HKDF
implementation for a deliberately non-secret peer. OpenSSL can refuse this
legacy group under a stricter policy; the service must preserve that
failure. The algorithm is not post-quantum or authenticated against
active attacks. No D-Bus handler exposes it yet; actual secret transfer,
session admission/Close dispatch, and libsecret interoperability still
need qualification. The separate vault remains encrypted at rest.

### Private-bus OpenSession and Close

The synthetic vault fixture now accepts the encrypted negotiation algorithm
on its explicit disposable bus. Plain and unknown algorithms are refused.
Admission checks the caller's unique connection name and both quotas before
running key agreement; malformed variants and locked vaults are refused
before cryptographic work. The reply is prepared before publishing the
session. Each live ID has a dedicated Close route, with stable storage only
for the route's lifetime. The daemon retires routes when their keys are
removed, including disconnect, Close, lock, and failed reply delivery.
Only the owning connection may close a live session. No real secret transfer
is exposed; the existing GetSecrets and CreateItem refusals remain.

Encoded unit tests verify the negotiation result, owner-only Close, quota
and lock retirement. The private-bus test goes through more independent
clients than the total session quota to verify disconnect retirement.
Two persistent GIO test connections also exercise foreign Close rejection,
owner Close, retired routes, and lock retirement. GIO is test-only.
A locked vault refuses new sessions until a separate unlock prompt exists.

### Read-only encrypted synthetic replies

This draft adds the isolated OpenSSL AES-128-CBC/PKCS#7 framing component
specified by the compatibility protocol. Encryption always uses a new IV.
Decryption returns an owned, bounded, locked allocation only after successful
library decoding; all invalid encrypted values use one error. CBC does not
provide integrity or authenticate a caller. The production vault still uses
its separate authenticated envelope. Incoming encrypted writes remain disabled.

The private fixture now implements a bounded GetSecrets read for its
synthetic data. It validates the request and session ownership before
accessing records, refuses duplicates and malformed paths, omits missing
IDs, and never writes a plaintext value to the response. The encrypted
response uses the requested owning session and content type. The fixture
continues to refuse plaintext negotiation and item creation. No shipping
provider, other keyring, or live credential data is accessed. The direct
encoded tests verify a binary value round-trip, foreign-session rejection,
duplicate rejection, and no reply after locking. The native private-bus
persistent-connection test also checks a synthetic encrypted read.

### Synthetic encrypted creation and replacement

The private fixture now accepts CreateItem with typed Label and Attributes
properties, a caller-owned encrypted session, an IV and encrypted value,
and an explicit replace flag. It rejects unknown or duplicate properties,
malformed input, foreign sessions and invalid encrypted values before a
durable update. Replacement requires the same complete attribute dictionary;
a superset is not a match and multiple exact matches are refused. The
success path is prepared before mutation and returned only after the
authenticated snapshot is durably committed. A stale or uncertain commit
that locks the vault also retires every transport key and Close route.
The worker keeps decrypted values in locked buffers and frees them on all
paths. The fixture remains noninstalled and synthetic-only; this legacy
protocol does not authenticate ciphertext or protect against active attacks.
Production activation, prompts, item methods and integration qualification
are still separate.

Direct encoded tests cover creation, replacement, unrelated superset
preservation, ambiguous duplicate refusal, reopen, malformed values,
foreign-session refusal and stale write retirement. Native qualification
adds a persistent synthetic client which negotiates a key, creates and
replaces an item, verifies its stable ID, and verifies its presence after
reopen. No live keyring is used.

### Individual synthetic item methods

The private fixture now registers individual object routes for existing
unlocked items. It retires the routes when an item is deleted or the vault
locks. GetSecret and SetSecret require a live session owned by the caller,
and use the encrypted value framing. SetSecret preserves the label and
attribute dictionary while durably changing the value and content type.
Read-only Label, Attributes and Locked properties are available while the
item exists and the vault is unlocked. Delete follows the protocol's
no-session signature only in the explicitly isolated synthetic fixture.
It prepares the no-prompt reply before durable deletion, and the ID is
never reused. The previous authenticated backup may retain encrypted
historical data; this is not a secure erasure claim.

Encoded tests exercise independent reads, owner-checked updates, metadata
preservation, reopen, durable deletion and retired IDs. Native qualification
exercises the new routes with two persistent synthetic connections, including
foreign-session rejection, route removal after deletion, and removal on
lock. Property mutation, GetAll/introspection, change notifications, prompt
authorization and real provider activation remain separate gates.


### Synthetic item metadata edits and notifications

The fixture supports Properties.Set for Label and Attributes, preserving
the value and content type. The complete attribute dictionary replaces
the previous one, with duplicate names refused. Locked is read-only.
Item GetAll enumerates the supported properties only; timestamps and
introspection remain separate work. Stale or uncertain commits lock the
vault and retire transport sessions. A successful durable mutation records
an ID-only change descriptor, then the fixture reconciles object routes
before emitting ItemCreated, ItemChanged or ItemDeleted. Property
invalidations contain names only, not metadata or secret values. A
collection lock invalidates Locked and Items without listing item IDs.
No notifications are emitted for rejected mutations. Encoded tests cover
durable metadata edits, malformed dictionaries, read-only properties
and change descriptors. Native fixture qualification includes metadata
round trips on the private bus; signal delivery and real provider
activation are not yet qualified.


### Item dates and introspection

Record payload v2 adds authenticated, encrypted Created and Modified
values as unsigned Unix seconds. The v1 decoder remains supported:
unknown historical dates stay zero and are never reconstructed from file
metadata. A successful create assigns both dates; a successful replacement
retains Created and updates Modified without moving backwards if the
wall clock regresses. Unrelated items retain their original dates.
The new payload is written only as part of a successful mutation; all
existing envelope and durability checks still apply. Collection-level
timestamps remain separate.

The private fixture now exposes those item properties as read-only
unsigned 64-bit values and invalidates Modified after durable edits.
Its static Introspectable descriptions expose supported methods,
properties and signals only. They do not contain labels, attribute
values, item inventories or session keys. Retired routes remain removed;
the synthetic session introspection route checks ownership. Service and
collection GetAll return accessible properties, omitting Items while the
vault is locked rather than pretending that the collection is empty.
Native tests exercise the metadata and introspection on the private bus;
this is not a production provider.


### Collection dates

Payload v3 adds the encrypted and authenticated collection Created and
Modified timestamps. The v1 and v2 formats remain readable. Initial
collection creation publishes the typed empty snapshot in the same
transaction as vault creation; item creation, replacement, metadata
edits and deletion update collection Modified with the existing
durability rules. Clock regression cannot reduce Modified. Lock and
unlock do not change timestamps. The locked collection does not expose
dates or item IDs, and GetAll omits those inaccessible properties.
Notifications invalidate Modified without exposing dates. Legacy
collection dates are unknown rather than inferred from file metadata.

### Trusted local setup/unlock controller

The standalone worker now has a local-only prompt controller. It checks
whether the authenticated vault exists before offering explicit setup or
unlock. An orphaned predecessor requires a separate recovery decision.
Setup confirms two independently held passphrase buffers and refuses
short new passphrases (minimum 12 bytes); unlock cannot initialize an
absent vault. Setup cannot replace an existing vault. The controller
owns page-locked bounded buffers and wipes them on completion, failure,
cancel, expiration or retirement. One monotone generation identifies
one prompt, and expires after 60 seconds. A stale generation cannot submit
input to the current prompt. The serialized worker consumes the active
ticket before deriving a key. Confirmation compares the fixed-size
zero-padded input buffers without logging their contents. A failed unlock
does not write any snapshot.

The noninstalled vault fixture now exercises this controller on seed
and reopen with synthetic constants. No real password or identity is
accepted from D-Bus or command-line arguments; the production provider
is still not activated. This increment is the local prompt's state and
consent machinery, not a graphical password entry window yet. The next
UI increment must keep the input buffer in the separate unprivileged
prompt process, use a private inherited channel to the vault worker,
render only masked length/status, cancel on close and timeout, avoid
clipboard/inspection/logging exposure, and preserve the explicit
setup/unlock distinction. The standard D-Bus Prompt object will report
completion/cancel only after the trusted local interaction is qualified.

### Private prompt result transport

A separate local prompt can return one framed result through an anonymous
pipe whose descriptors are created and owned by the worker. The bounded
record has a version, action, mode, generation and two lengths. It has no
pathname, listener, sender-provided routing, or public bus endpoint. The
worker requires the expected generation and mode, an exact frame and EOF
before submitting to the local controller. It retires the ticket on errors
and uses an absolute boot-clock deadline, including time spent suspended.
The byte buffer is page-locked and wiped on every exit. Wait only on the
independent vault worker, never on the compositor.

The noninstalled subprocess fixture accepts just an inherited read
descriptor and an explicit synthetic runtime directory. The harness
creates a private anonymous pipe, passes the read end to the fixture,
writes only synthetic values and closes it. It checks cancellation, stale
generation, truncated and trailing bytes, a complete packet without EOF,
successful setup, refused replacement, wrong passphrase and authenticated
reopen (no snapshot changes from unlock). Production child launch,
graphical prompt and Secret Service Prompt completion are not wired in
this increment.

### Standalone graphical prompt fixture

The noninstalled RediWM app-kit dialog renders setup and unlock variants,
using the shared button widgets and theme. It deliberately omits clipboard,
primary selection, input methods, and client inspection; its optional
private keyboard hook bypasses general-purpose UTF-8 and compose buffers.
Direct XKB output goes into a page-locked scratch buffer, wiped after each
key, and input accumulates in the locked buffers. Only a bounded string
of bullet glyphs enters the renderer. Focus loss wipes both fields; close
and suspension close the pipe and wipe all inputs. The worker still
checks the ticket, complete frame, deadline, vault presence, and password.
The UI receives only an explicitly inherited nonblocking write end of a
same-user anonymous pipe. It has no vault path or ordinary D-Bus interface.

The manual harness creates the disposable runtime for its worker, opens
a fresh anonymous pipe for each of setup and unlock, and launches the
standalone dialog on the user's existing Wayland session. The dialog
clearly labels itself a test fixture. Run `zig build test-secret-prompt-ui`
with only the sample test passphrase printed by the harness; no live
keyring or real credentials are needed. `zig build build-secret-prompt-ui-fixture`
compiles the UI without opening a window. There is no production
installation or provider activation. A two-way status channel and
standard D-Bus Prompt lifecycle will be separate increments.

### Two-way local prompt status

The worker returns exactly one fixed-size, generation-bound status record
through a second inherited anonymous pipe. The status enum contains only
success, cancellation, authentication failure, invalid input, expiration
or an unspecified failure. No exception text, password, label or paths
are sent to the window. The nonblocking window reader accepts a complete
record only after EOF; malformed, stale, partial and oversized status
records are not confirmation. The UI clears inputs on submission, waits
without accepting further credentials, and displays success only for a
verified worker response. A missing result is reported as unverified,
not success or a presumed rollback. Close, timeout and suspension retire
both descriptor ends available to the UI. This is still the disposable
fixture; there is no production provider or real keyring access.

Automated private process tests now verify the exact returned status
record for cancel, malformed input, timeout, setup, refused replacement,
wrong test passphrase and authenticated reopen. The manual graphical
harness waits for the confirmed result before the person closes each
dialog.

### Secret Service Prompt object lifetime

Locked collection Unlock returns an empty immediate list and a single
owner-scoped, monotone prompt object path. Unlock of an already unlocked
collection returns the canonical path immediately and no prompt.
The fixture accepts the canonical collection and default alias only;
item unlock and collection creation remain separate. Prompt(window-id)
does not accept credentials, and a window identifier grants no consent.
Only its creating unique bus owner may start, introspect or dismiss it.
A repeated start, foreign owner or old path is refused. Lock, dismissal,
deadline expiration and owner disconnect retire the route; the ID is
never reused.

The trusted local completion method will only report acceptance after
the authenticated store is already unlocked. Item routes are restored
before Completed(false, variant ao) is sent. Dismissal sends
Completed(true, variant empty ao). A completion signal is addressed to
the original unique owner rather than broadcast. The private fixture
defaults to dismissal and permits a synthetic acceptance only in its
explicit locked-prompt-accept mode, using its disposable seeded password
through the local controller; no bus input supplies that password.
This is not a production prompt launcher. The native private-bus harness
tests two persistent clients, owner rejection, one addressed completion
per prompt and retirement. The real graphical child lifecycle and
production registration remain unqualified.

## Current fixture qualification and production boundary

The earlier sections record the individual increments. The current
noninstalled fixture now connects the graphical setup/unlock flow to its
private daemon, receives exact frames without blocking on input, owns its
prompt child, and returns an owner-addressed completion only after the
authenticated synthetic vault unlocks. The daemon's event loop watches the
actual child identity and reaps it. It does not execute a client-supplied
command or accept a passphrase via D-Bus.

The graphical fixture uses the shared dialog, secret field, and button
components. Its eye is a press-and-hold reveal: release, leaving the eye,
focus loss, new key input, resize, submit and retirement restore masking.
The sensitive text path bypasses its ordinary caches and the temporary
layer is scrubbed after compositing. Visible revealed pixels can still
be captured or retained by a compositor; this is not proof of production
capture protection. Use only the disposable passphrase printed by each
test harness.

The real libsecret qualification on a fresh isolated bus checks encrypted
session negotiation (plain is refused), synthetic store, lookup,
replacement, daemon restart and deletion that survives reopening.
The at-rest scheme uses a 256-bit symmetric key; the interoperable legacy
wire negotiation is not a post-quantum protocol.

The startup qualification is fail closed: no normal desktop consent or
qualified installed provider means no startup, and unknown/activatable/
running providers are not replaced. A second fresh absence check narrows
the race; a no-queue, no-replacement name claim must still win on its
fresh connection. The fixture's race test uses dummy peers on an isolated
bus, not the user's keyring.

Before promoting this to an installed provider, qualify:
- the session owner's authentication UI and capture/inspection boundary;
- lock/session end, prompt retirement, crash and restart behavior;
- provider installation and first-run setup with explicit local consent,
  no automatic replacement, conversion, or access to existing keyrings;
- independent review of encrypted storage, wire protocol, crash handling,
  and failure paths, including the oldest supported platform.

The noninstalled fixture is not the installed provider. Keep the
production readiness gate closed until this qualification is complete.
SSH agent management remains a separate feature using the existing
OpenSSH agent rather than importing private keys into App Secrets.

Native commands:
- `zig build test-secret-vault test-secret-provider-probe`
- `zig build test-secret-prompt-transport test-secret-prompt-spawn`
- `zig build test-secret-vault-daemon-bus test-secret-vault-libsecret`
- `zig build test-secret-prompt-ui`
- `zig build test-secret-vault-owned-prompt` (dismiss, lock and client
  disconnect retire the child; the final generation requires the
  disposable test unlock and must be reaped).

### Optional login unlock

Offer the existing keyring behavior only as an explicit opt-in. An
independently reviewed, trusted local authentication integration may
attempt vault authentication after a successful ordinary password login,
when the password is available within that authentication boundary. A
matching password unlocks the vault; a mismatch or any unavailable
authentication result leaves it locked for manual unlock. Biometric,
hardware-token and automatic login do not imply a vault password.

Never save, log, export, or send the login password as compositor IPC.
Do not retain or replay it to enroll SSH keys. The metadata-only policy
tests eligibility and authenticated results; it never obtains or relays
the login credential. Deployment of a login adapter remains gated on
separate security review and local authentication qualification.

### Login integration review gate

The independent `[services].secret_service_login_unlock` preference is
reserved and defaults to false. Changing it does not enable an authentication
adapter, affect another provider, or alter the system login configuration.
Control Center must not present it as an effective unlock option until the
provider and integration have passed review.

Use an established, audited local authentication boundary. Separate the
session's authentication result from vault decryption. A successful login
is not itself a vault key. The vault remains owned by the unprivileged
service, outside the compositor and display manager.

Qualification must demonstrate with disposable data that disabled,
unavailable, failed, passwordless, and non-local login cases leave the
vault locked; an unavailable vault must not interfere with login. Verify
concurrent sessions, logout, lock, suspend, and manual fallback. No
authentication secrets may be logged, retained, exposed over generic IPC,
or stored in configuration. Fingerprint support is outside this increment.

### Production vault path prerequisite

The production path resolver opens an existing absolute user-data root by
walking one component at a time, refusing symlinks, ambiguous components,
and directories writable by other users. The final data root must belong
to the desktop user; the fixed `rediwm/app-secrets` child is created private
and retained through a descriptor. A pre-existing nonprivate vault directory
is refused without chmod, replacement or data access. The path helper requires
an already qualified session/startup caller; missing ancestors fail closed.
Opening the directory is not vault setup and creates no snapshot. Filesystem
qualification uses disposable synthetic directories only.

This prerequisite does **not** install or start a Secret Service daemon, claim
`org.freedesktop.secrets`, or promote a fixture. Production setup, trusted
prompt UI (capture and inspection), and session-owned lock/suspend/logout
lifecycle must still be qualified. The startup preference remains a policy
only until that real entry point has independent security and native review.

### Private lifecycle guard prerequisite

The production-use lifecycle model and fixed 16-byte protocol are tested with a disposable vault and synthetic route/prompt actor. Only an inherited, session-owned private ordered channel may carry these packets. The supervisor must use its existing verified compositor lock reporting, trusted suspend and session/bus loss notifications. Sequence errors, malformed packets, unknown events and EOF force terminal retirement. A lock or suspend clears keys, pending prompt state and queued results before the adapter retires child prompts and ephemeral routes. Adapter failure closes the public transport. A subsequent ready/unlocked event permits a local prompt but never unlocks the vault. A stale successful authentication result forces retirement and lock.

This change does not open a socket, start a provider, register a service or grant public access. Before production activation, implement and independently exercise the actual inherited transport and route/child adapter (including socket-peer ownership, complete-packet reads, send-failure shutdown, and polling/draining lifecycle before public dispatch or publishing authentication results). Qualify prompt capture/inspection protection, secure first-use setup, ownership competition, suspend, logout and fail-closed restart on the installed entry point using synthetic data only. No PAM password relay, login unlock, real keyring or real secrets are part of this increment.

### Private lifecycle socket prerequisite

The dedicated supervisor-to-provider transport uses an unnamed AF_UNIX SOCK_SEQPACKET pair, initially nonblocking and close-on-exec. The sender consumes one sequence per packet and closes on partial send, failure or backpressure. The receiver claims the explicitly inherited endpoint and restores close-on-exec before public work. Type/family checks are defensive; endpoint custody must come from the verified supervisor, not a public fd, command-line selection or environment. The receiver uses recvmsg without a control buffer, rejects wrong size, MSG_TRUNC, MSG_CTRUNC, EOF and other failures, and drains in order to EAGAIN before returning. A bounded flood fails closed instead of allowing public work with an unproven control queue. Every terminal result closes the private socket and retires the guard; the future supervisor must stop/reap its provider on send failure.

Synthetic socketpair tests exercise the real kernel packet transport and the lifecycle model; they do not spawn an actual daemon or prove inherited FD custody across an actual exec. The production spawn adapter must close the supervisor copy of the receiver immediately, inherit only the designated fd and prevent all later child leakage. It must integrate verified lock/suspend/bus/logout sources and actual route/child retirement, process control before public work and local authentication results, and stop the daemon when lifecycle authority is lost. No provider is connected or installed here.

The fixed path resolver now requires a successful parent-directory fsync even when the child already exists. A retry cannot treat a directory entry left by a previous failed fsync as durable. Synthetic failure injection verifies that the second failure is still rejected and successful retry reopens the same private directory.

### Controlled private-bus actor qualification

The noninstalled synthetic vault daemon now has an explicit controlled fixture mode. It claims one inherited lifecycle endpoint and uses the shared actor adapter to retire its real session/item/prompt handler owners. The actual event-loop bus source drains control before reading, before writing, and at request/authentication publication boundaries. A trusted lock with queued bus output is terminal: the stream may contain a partial message, so close and wipe it rather than send stale results or discard a suffix and continue. The actor closes and wipes pending prompt input, retires status output, kills the owned child and lets its child watcher collect the process. Terminal shutdown performs final reaping. Desktop ready/resume only permits a new local prompt, not an unlocked vault.

The controlled fixture lane executes a private bus process and the existing noninstalled daemon with one explicit inherited lifecycle descriptor. A disposable headless prompt executable receives only its two private pipe descriptors plus standard streams. It uses only the seeded synthetic password, never a live keyring, real user passphrase or graphical session. The test exercises the real route registrations, locked request gating, owned-child retirement, a new independent synthetic authentication, suspend/resume and EOF shutdown. The existing fixture modes and service name stay unchanged. Use `zig build test-secret-vault-controlled -Doptimize=Debug` (or ReleaseSafe) as a non-root user with a private D-Bus daemon, GIO/gdbus and procfs. This step is not covered by ordinary CI unless explicitly invoked.

This is still not production provider startup. The real supervisor must own the sender and delegate exactly one designated endpoint through its authenticated primary-session spawn path, with explicit stop/reap and verified lock/suspend/logout/bus-loss notifications. The fixture harness exercises exec inheritance and child descriptor closure but not primary-session authority. Before activation, qualify a capture/inspection-protected prompt, separate local first-use setup, secure production authentication path, non-activating duplicate-provider checks and no-queue ownership. A queued control report cannot retract already delivered data; the real session supervisor must sequence screen lock/suspend transitions and provider retirement with the capture/prompt boundary. No login/PAM secret relay or public activation is enabled by this increment.

### Session owner custody and startup prerequisite

The isolated Secret Service stack is reconciled with next's #785 bounded D-Bus receives and image worker changes. Both histories and all original blobs/modes were preserved by an actual two-parent merge. The guarded actor still calls the normal bounded `Connection.read` only after draining lifecycle, drains at every method/result boundary, and drains again before `Connection.write`; oversized frame discard remains intact and does not create a bypass to unguarded output.

The new session-owner module starts nothing without a successfully acquired primary Publication lease, an enabled preference and an independently qualified provider binary. The installed login supervisor must supply the lease from its existing verified local-login path, never an environment flag. The session owner first performs non-activating absence discovery using a fresh explicit bus connection. It creates a dedicated unnamed lifecycle pair and delegates only fd 3 in a separate child process group; the parent closes its receiver copy immediately. The fresh controlled provider restores close-on-exec before any probe, then makes two complete negative probes (ListActivatableNames and NameHasOwner) on fresh connections. Any unavailable, malformed, running or activatable result disables the attempt. It consumes the claim grant once, uses RequestName(DO_NOT_QUEUE) with no replacement, and accepts only PRIMARY_OWNER on its fresh connection. The controlled fixture claims only its disposable fixture name; the existing standard-name read-only compatibility probe uses an isolated test bus.

The supervisor owns a process identity handle plus its private sender. EOF or terminal shutdown closes the sender, waits a bounded grace, and if necessary terminates/kills the still-owned process group before reaping. A send failure terminates its owner; no retry or takeover. The fixture runs actual supervisor and provider exec with a real disposable Publication lock and synthetic login backend, verifies the child PID owns the fixture bus name, checks disabled/unqualified/unverified/conflicting leases, missing/running/activatable-provider refusal without activation, both the parent and fresh child's discovery, concurrent lease contention, actual lock/suspend/child-route retirement, logout/compositor-loss reports, EOF and real bus-loss cleanup. The fixture-only stdin command channel supplies synthetic events; it is not present in any installed entry point.

Run `zig build test-secret-vault test-secret-vault-controlled test-secret-vault-supervised test-secret-provider-probe -Doptimize=Debug --summary all` and ReleaseSafe. The Nix unit-test derivation runs both modes explicitly. This does not yet wire actual session supervisor event sources, claim `org.freedesktop.secrets` on a live bus, install a provider, access a user vault, or activate any default. Production integration must use nonblocking admission while servicing trusted login/compositor notifications, exclude the owned provider from generic adopted-child reaping, verify its unique name/PID and lease, forward verified lock/suspend/logout/bus-loss signals, and preserve bounded shutdown. Capture/inspection-safe masking and protected first-use/local unlock remain separate security gates. Independently review and exercise the actual installed path with disposable data before enabling any production policy. No login/PAM secrets or SSH migration.

### Actual login-supervisor loop integration (private opt-in fixture)

The next integration preserves the Clint #782 merge and X11 retirement changes while retaining the already-qualified #792 private stack. The actual login supervisor's poll loop accepts an optional, separately owned provider relay only when the caller has the acquired primary Publication lease. The installed `rediwm-session` call explicitly supplies null, clears any ambient reporting selector, and never launches a provider. The opt-in selector is set for the supervised compositor only when a relay is active; it merely requests reports, not login or startup authority.

The supervisor handles exact packets on the inherited compositor socket, rejects truncation/ancillary data, and polls the provider process identity alongside the compositor and session signals. It excludes that provider from generic adopted-child reaping. Lock, suspend and loss reports retire the provider's routes or channel; compositor death, EOF, logout, authority loss, publication failure and actual provider bus/process loss stop and reap the owned process before any compositor restart. Provider loss alone does not restart it or end the desktop. The shared compositor activation reporting path verifies the immediate parent socket before optional reports; failure to deliver a lock or defensive report closes its write side so EOF retires provider custody. The authenticated login-manager callbacks send defensive suspend/shutdown/authority-loss reports, with no resume unlock. Neither the generic activation readiness JSON nor an unlock report before separately confirmed authority opens the vault. Only the disposable compositor asserts authority-ready in this increment.

The `test-secret-vault-session-loop` lane uses the real session supervisor, its actual private compositor exec socket, an acquired disposable Publication lock and in-memory login-manager publication backend. It exercises the earlier actor's actual private-bus route and prompt-child tests while verifying readiness/authority fencing, exact ordered lifecycle delivery, lock/suspend, stale prompt-frame retirement, logout, compositor loss, live-compositor channel EOF, oversized packet retirement, and real provider bus loss without terminating the desktop. This lane is included in Debug and ReleaseSafe Nix unit-test qualification alongside all previous private fixtures. No real login manager, session bus, user vault or installed provider participates.

Production activation remains disabled. Before any standard service is installed or claimed, establish an independently verified lifecycle monitoring subscription and login-state evidence, securely bind owner identity to the actual verified primary session, and coordinate lock/suspend/prompt retirement acknowledgements with the relevant screen/capture and inhibitor boundaries (packet send alone does not prove retirement). Implement the protected mask-only local setup/unlock and capture/inspection restrictions on both compositor backends, then independently review and qualify the actual installed path using disposable data. No PAM or real user migration.


### Terminal retirement fence before protected input or suspend (private prerequisite)

The login supervisor now has a one-shot terminal retirement request on its
existing inherited compositor socket. Ordinary session publication is not
trusted input readiness. A positive response requires a previously established
primary lease and explicit authority, successful terminal packet delivery,
voluntary zero-status exit in the first grace interval without any supervisor
TERM/KILL escalation attempt, collected leader, and absence of its private
process group. A clean exit code alone does not establish voluntary retirement:
a TERM handler can exit zero, and a closed peer can exit zero after failed send. The
supervisor takes a bounded, checked group-membership snapshot while the
unreaped leader reserves its identity. Any read error (including partial
Linux directory iteration), known additional member or ambiguous lookup
prevents positive acknowledgement. For an eligible voluntary candidate it
requests **no group SIGKILL**: cleanup must not manufacture the absence it
later checks. Other stop paths retain group cleanup before leader collection.
After collection it performs only an immediate read-only group absence
query, never a group signal or wait on a potentially recycled PGID. If the
candidate still has a group, refuse authorization without numeric PGID
cleanup. This process-table snapshot is not a general production containment proof;
qualification of actor post-child-reap acknowledgement or reserved group
custody remains required. Missing authority, expired lease, ambiguous group status, timeout, forced
termination, repeated request, or lost transport cannot authorize a positive
response. The provider does not restart in this login after the request.

This gate is deliberately conservative and private. A suspended or captured
session with a real future provider must not expose secrets because a
supervisor merely accepted a control packet. The existing nonterminal lock
and suspend fixture reports do not constitute this fence. No production
caller requests it yet. The fixture calls the actual supervisor with an
isolated process group, synthetic vault, private bus and synthetic prompt.
Positive receipt requires the provider and prompt to be gone at receipt;
the separate existing EOF, lock/suspend and bus-loss tests remain.

This is **not** a capture or display-presentation acknowledgement, and
group absence only covers contained descendants. It does not qualify a
helper that escapes the group. Before a live provider may start, qualify
trusted login/power/lock subscription and delay-inhibitor ownership;
query authoritative current session state after subscription and retire
on errors, owner changes or ambiguous state. A protected-input gate needs
a separate renderer/capture epoch and output-presented fence on both
backends, retirement of active capture/preview/inspection and foreign
input routes, and generation-bound physical input capability. Resume does
not unlock. Do not make the terminal barrier a default suspend action;
the eventual resumable path must await actual prompt child reaping, vault
key/data retirement and capture fence completion before acknowledgement.

A compositor-owned mask-only modal can enforce the input and capture
barrier atomically, but putting plaintext in its renderer broadens the
trusted computing base. Prefer a separately owned prompt capability on a
private inherited channel if the compositor can restrict input to that
capability, present only mask count, and enforce capture exclusion before
admission. A normal Wayland toplevel, app identifier, public IPC selector
or ordinary readiness token cannot supply this trust. No reveal,
clipboard, IME/password accessibility exposure, injection, or shared
app-kit password painting. Separate setup and unlock generations and
wipe/retire on focus, lock, suspend, display loss and logout. The final
architecture needs independent security review before real vault access,
public service ownership or login unlock.

Production blocker: if a lock report cannot be delivered and shuts down the
compositor's lifecycle write side, the existing restart path can retain stale
unlocked state. Before enabling a live provider, lose the desktop authority
fail closed on channel error and either require the next compositor to start
locked or end the session. Test the failed-lock-report + crash/restart path
with synthetic inputs in the separate trusted authority increment.


### Login/power observation and crash fence (private authority prerequisite)

The real login supervisor now starts any replacement compositor locked if
the predecessor had an attached private provider relay. This conservative
rule runs after final reports are drained, including process-exit-before-EOF
and stale unlocked reports. The retired provider is not restarted. An
ordinary login with no relay keeps its existing restart policy. The actual
private session-loop fixture makes a compositor lose its control write
side and crash after a stale unlock, then proves its replacement receives
the lock request before readiness and has no provider reporting selector.

Successful ordinary publication creates a new generation. Re-publication
retires prior interactive routes, clears old authority and cannot open a
prompt on an unlocked report alone. The fixture-only explicit confirmation
is bound to the currently published generation; it is not a live input
attestation. The test exercises the actual private actor and bus before
and after re-publication.

The actual power link now accepts an owner observation only from the bus
daemon's complete GetNameOwner reply with a unique name. Selected session
paths come only from a complete GetSession reply from that exact owner and
the current generation, with backend-specific canonical paths (CK2 also
requires its exact selected path). Owner reset invalidates pending and
observed generations; matching Lock signals must have the current owner,
selected path and complete empty payload. Malformed/ambiguous replies,
subscription enqueue errors, malformed owner changes, disconnect and
signal identity failures report defensive loss only. Saturation cannot
reuse an observation generation. The existing power test suite adds an
invalid path followed by a new owner and valid selected path.

This is not a positive production authority claim: a queued AddMatch is not
a subscription acknowledgement, a returned path alone does not establish
current Active/local/session identity, and LockedHint is a write, not an
unlock proof. Before live activation, verify actual subscription replies,
query current selected identity/Active after successful subscription,
retire on owner/path/session removal and ambiguous state, bind that observed
generation to the supervisor's verified lease, hold the real delay
inhibitor until bounded retirement, and qualify protected input/capture
fences independently. No ordinary readiness or resume unlocks a vault.


Independent review: a valid or malformed owner change must invalidate the
old sender, selected path, pending replies and generation before any
fallible signal-handler registration. The shared retirement helper is tested
with a failed re-registration; stale work cannot remain current.

The existing authority-ready packet is only a synthetic fixture assertion:
it carries no generation or verified lease attestation. A delayed future
positive observation requires a protocol-bound generation and confirmed
lease identity, not merely the receiver's current counter. Before public
provider exposure, retire the previous authority and sensitive routes
**before** publishing a replacement activation environment, not after
publication. These remain production gates; the current fixture-only
re-publication test does not qualify that ordering for a live provider.


### One-use lease/publication challenge and independent observation model

The previously generationless synthetic authority-ready packet is now
refused. The actual login supervisor issues a fresh random challenge only
for an acquired Publication identity and a current publication generation.
The fixed private packet binds lease acquisition generation, publication,
monotonic challenge serial and nonce. The response is an echo, not proof:
an independent verifier must also supply checked observation of the same
ticket and selected session. No installed verifier or positive sender is
wired, and the normal session still supplies no provider relay.

The observation model copies a complete unique-owner reply, checks exact
subscription acknowledgements (owner change before path resolution; selected
state, lock, session removal, sleep and shutdown before properties), exact
selected-session path reply, and property replies from the same unique
owner and pending request path/generation. It requires selected identity,
matching UID, active state, non-remote session and a non-locked hint. The
last is only a negative gate, not input proof. A separate trusted input
confirmation is mandatory. Any malformed, duplicate, stale or negative
result retires the observation. The current model qualifies only Linux
logind wire shapes; CK2 must receive its own checked backend adapter.
An actual D-Bus caller must correlate each pending serial and path with
the supplied ticket; neither a caller-provided property field nor a
self-reported compositor packet proves provenance.

Lock, suspend, loss, EOF and publication change revoke pending and accepted
challenges. Resume/ordinary readiness does not grant authority or unlock
the vault. In the private fixture the new publish transaction invalidates
the old grant and enqueues a lock **before** environment writes; the mock
Publication checks those writes cannot occur with old authority present.
For a real exposed service, complete actor retirement acknowledgement
must precede publication, not merely the enqueue.

The actual supervised private-bus fixture uses an explicitly noninstalled
synthetic observation verifier and raw mock D-Bus replies, not the host's
login manager or a real user's input. Its genuine private actor requires a
new challenge after lock/suspend, refuses a replay, a stale publication or
pending lock/suspend callback, wrong lease/nonce, truncated and old static
packets, and all eleven negative observation cases even when the echo is
correct. The dedicated model tests also require identity/generation matches
and reject an echo without independent proof. Non-synthetic login-manager
authority remains unqualified: the existing blocking login_bus reply drops
sender metadata, while the existing power path only queues subscriptions.
Production must maintain confirmed, ongoing owner/path/property/signal
observations and revocation tied to the actual verified lease, then obtain
separate protected physical input and capture/presentation proofs. A
one-shot query, selected path, LockedHint, generation token or synthetic
fixture success does not implement that proof. No user vault, standard
service claim, Signal, password, PAM or SSH integration is authorized here.


### Persistent checked login-manager observer transport

The read-only Linux observer is a reusable adapter on an explicitly supplied
D-Bus address. It has no installed caller or default host fallback. The
noninstalled fixture acquires a disposable synthetic Publication lease,
owns two independent D-Bus connections as its mock login-manager peers and
uses the actual D-Bus client in a third connection. Neither mock peer
claims the actual login-manager name. No request activates a service.

The adapter has one pending call at a time; each callback checks the
captured observer generation, exact reply serial and expected sender in
addition to the D-Bus dispatcher's correlation. It resolves the unique
owner, confirms the owner-change AddMatch, rechecks owner identity, resolves
the exact selected session path, confirms selected state/lock/removal and
sleep/shutdown subscriptions, and only then submits typed Id/User/Active/
Remote/LockedHint/Seat property requests addressed directly to that unique name.
The required login1 Seat variant contains a name and object path. This
private Linux slice supports canonical alphanumeric seat names beginning
with "seat" and requires the matching login1 seat path. Empty or escaped
names fail closed. The synthetic input fixture matches that owned name
against its independent active seat registration before sealing and again
on each scripted edge. Device identity, generation and the existing
physical-device filter must also match. This is a rejection boundary.
Neither seat metadata nor an echoed challenge can confirm input.

The installed relay stays null. Still required are an authenticated
supervisor-to-compositor handoff tied to the current publication, direct
local seat enrollment under that lease, exclusive routing before any
client delivery, and independently proven clean retirement. No live
keyboard data, login credentials or service activation are needed for
these private tests.
A final owner recheck closes the initial lookup/subscription race. An
unconfirmed or failed subscription, stale/malformed reply or disconnect
cannot establish a complete observation. The pending path is borrowed
from the immutable owned observation of that generation; restart destroys
old transport before replacing it. Lease identity and challenge must
match, and an old challenge serial cannot re-observe a new generation.

A selected property mutation conservatively invalidates the entire
snapshot, not merely a cached Active value. Matching Lock, SessionRemoved,
owner replacement, sleep, shutdown and actual bus EOF independently retire
it. Actual transport closure is terminal for this observer/login, even
when it follows an owner-loss signal or a failed pending call; the close
callback records disconnect and no start can silently recover lost
subscriptions. After confirmed sleep the same observer refuses new starts without
tearing down the current subscriptions until a valid resume arrives on
the same live transport from the pinned unique owner. Owner loss,
disconnect, malformed signals or selected-session removal during this
interval make the fence terminal; a delayed old-owner resume cannot clear
it. Shutdown (including cancellation) is terminal in this scoped adapter.
A fresh challenge plus all new acknowledgements and reads are required
after resume; resume does not itself grant authority. No input proof
is produced: stateComplete is not ready, the observer never calls
confirmInput or emits positive supervisor authority.

The dedicated disposable fixture covers valid observation, foreign path
Lock isolation, selected Lock, Active loss, sleep/resume and fresh epoch,
session removal, owner replacement, shutdown, wrong sender from a second
bus peer, wrong reply serial, wrong selected path/identity, inactive
state, a Lock signal before the pending property reply, denied AddMatch
under private bus policy and actual bus-daemon disconnect. It also refuses
fresh serials during sleep, refuses shutdown/cancellation restarts, and
stays fenced after owner loss, malformed lifecycle events or EOF during
sleep. EOF tests wait for actual closure and verify no waiting query,
no complete observation or fresh start, including an outstanding
GetSession query separately from the observed and sleeping states.
It is compiled
and executed as test-secret-authority-observer in both Nix modes. These
are actual D-Bus transport and mocked manager semantics, not host logind
qualification. Deployment still needs verified host login selection,
continuous authority and input/capture retirement,
independent acceptance-time state revocation and delay-inhibitor ownership
(including the interval before subscriptions are confirmed). A real
SessionRemoved must retire the supervisor's selected lease; the synthetic
exercise reuses a fixture lease only to test independent observation paths.
The current adapter is Linux wire-shaped only; CK2 requires independent
qualification. Do not wire it to live provider startup or infer input
authorization from a complete read-only observation.

### Private supervisor observation lifetime

Only the noninstalled fixture supplies a watch to the supervisor relay.
A successful publication starts one query for the acquired login lease
and publication generation. The supervisor polls the Wayland loop fd
beside the existing child and compositor descriptors. It checks the
current lease and observer generation before and after dispatch, then
tears down a retired transport outside its callbacks. Owner loss, stale
identity, selected login invalidation or EOF retires the private child.
Lock and suspend reports cancel observation before forwarding the
negative lifecycle event. Unlock and resume cannot restart observation.
A publication change cancels old callbacks before writing new state.

The observation challenge never enters the grant gate. The watch cannot
be combined with a synthetic verifier, authorize input, unlock the child
or satisfy the positive retirement barrier. Installed sessions supply
neither a watch nor a relay.

`zig build test-secret-observer-revocation` exercises the checked lease
and revocation paths with seeded pending metadata and no bus. The full
`zig build test-secret-authority-observer` also requires Unix sockets and a
private dbus-daemon. Its session case keeps the disposable compositor
alive until the lifecycle sink sees EOF after a mock login-manager lock
during a pending query. Other cases exercise the same relay directly
with real private peers. No case tests host logind or a real vault.

### Private sleep-delay custody

Only the noninstalled observer fixture supplies delay custody. Its mock
login manager returns a real pipe writer over D-Bus. After confirming
the negative signal subscriptions, the observer sends a non-activating
sleep delay request to the pinned unique owner. It checks generation,
sender, serial, signature and one descriptor before duplicating the
borrowed FD with close-on-exec. State queries and the final owner check
still run. No input proof or provider grant follows.

In this mode lock, sleep, republication and loss retire the child.
Cancellation destroys the observer connection first. The supervisor
retains the duplicate through terminal delivery, voluntary clean exit,
leader-only inspection and confirmation that the group is gone. Missing
evidence holds it until the four-second fixture cutoff measured from
retirement entry. A late receipt counts as timeout. Neither outcome
acknowledges the compositor retirement barrier.

The offline test uses a real pipe and synthetic replies. The private-bus
suite also observes pipe closure, including a clean child exit without
terminal delivery, an owner change, EOF, a wrong sender and a stale FD.
The full supervisor case injects lock during the pending Active query.

This synchronous qualification path has no installed caller. It does
not cover the interval before acquisition, negotiate a host delay budget
or establish host logind authorization. Live integration still needs
independent protected input, prompt and capture retirement, containment
and a nonblocking budget shared with screen lock before sleep.

### Private nonblocking retirement

The opt-in `relay_delay_async` fixture binds a single retirement worker
to one supervised child. A negative observation fences the relay and
cancels its observer before handing terminal delivery, escalation,
group inspection and collection to the worker. The supervisor defers
adopted-child reaping until completion so it cannot change that snapshot.
The worker never owns the delay descriptor or grants input.

The supervisor polls the completion wake alongside its other descriptors.
It uses the earlier of the existing renderer deadline and the original
four-second delay cutoff. Only a matching watch and publication with a
voluntary terminal receipt before cutoff can close the delay early.
A missing, stale or late receipt cannot acknowledge a barrier. Timeout
releases the delay while cleanup remains terminal. Teardown settles the
same cutoff and joins before generic descendant cleanup. Worker startup
failure falls back to synchronous cleanup with the original cutoff.

The disposable host holds the terminal sink open until the compositor
receives a refusal on its inherited session socket. A synchronous waiter
cannot complete this exchange voluntarily. The offline test checks a
real worker wake without a child, repeated refusal, stale generation
and timeout on a pipe. Existing synchronous fixtures remain separate.

This tests retirement after private FD acquisition only. It does not
supply a host sleep budget, pre-acquisition coverage, production process
containment, protected input or a presentation and capture fence.

During private asynchronous delay custody, the supervisor drops replacement
readiness and X11 retirement packets without running a publication transaction
or sending a readiness reply. Either packet disqualifies early release.
The poll loop checks the current verified lease before accepting completion,
and teardown checks again after waiting. Loss or replacement stays disqualifying
even if a later sample matches. The original cutoff is a poll-loop deadline.
Scheduling and unrelated loop work can still delay actual FD closure.

### Private observer loss and modal retirement

The noninstalled observer fixture can bind one synchronous loss callback
to a complete observation's exact challenge and manager generation. The
observer retires its state and consumes the callback before notification,
including when the supervisor cancels the watch before transport teardown.
The caller keeps the modal at a stable address and detaches before freeing
it. The callback only invalidates local state. It must never dispatch the
bus or restart the observer.

Run `zig build test-secret-observer-revocation` for the supervisor paths
with synthetic checked replies. Lock, suspend, publication replacement,
generation drift and lease replacement must wipe both locked fields before
another input or timer. The fixture rejects stale input and keeps capture
closed through a discarded replacement and resource drain. The private
bus cases in `zig build test-secret-authority-observer` additionally
exercise login signals, owner loss and disconnect.

The fixture supplies synthetic seat events, sealing and two output receipts.
Observation alone cannot open the modal and input confirmation stays false.
Installed sessions still have no relay. Enabling one requires independent
trusted seat provenance, a protected renderer and private editor with
capture exclusion, actual clean presentations and resource drain, plus
verified worker retirement and installed client interoperability.

### Private seat provenance fixture

On Clint the last useful boundary is `Input.key` in
`src/native_direct_input.zig`, before seat-wide key collapse. The
libinput event still has device identity, state, evdev code, microsecond
time and seat key count. Device registration owns the libinput seat and
keyboard capability. `sendKey` also handles unplug cleanup and drops device
identity. The listener in `native_seat_input.zig` serves nested keyboards
too. Neither downstream path can attest direct origin.

Classic must check the live backend device at `Keyboard.handleKey` before
`processKey`. The IPC keyboard in `input/virtual.zig` emits ordinary key
events. Synthetic devices, virtual keyboards (including input methods),
nested backends and shell repeat must stay outside the trusted path.
A negative virtual flag alone cannot establish hardware provenance.

`zig build test-secret-observer-revocation` uses a synthetic registration
and direct-event records with the same metadata as Clint. It runs the
existing strict DWT device classifier against mock udev properties and
uses its held-key tracking. The fixture exercises one printable test key
after a synthetic seal. It binds the checked observation, challenge,
modal permit and source generation. Replug with pointer reuse, identity
loss and stale challenges must retire and wipe before further admission.
The classifier is only a filter. A sysfs path cannot attest a physical
human action. No backend listener is installed or real key read.

Before enabling input, the compositor must own registration epochs,
start with a drained queue and no held keys, exclude competing routes,
and revoke synchronously before unplug, focus, VT, lock or lease loss.
Verify on a disposable seat with a synthetic test pattern that only a
new physical edge after protected presentation changes the mask, that
virtual input and queued repeats cannot, and that cancellation leaves no
client events, captured pixels or stale editor submissions. Confirm clean
presentation on every affected head and resource drain before reopening.
