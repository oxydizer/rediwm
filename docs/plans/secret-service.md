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
3. **Opt-in activation.** Check for a running or activatable provider and
   leave it alone by default. Offer an explicit, reversible provider choice
   only after the service is qualified. A daemon can share the user bus
   across desktop sessions; only its actual owner may stop it. No implicit
   migration, masking of other keyrings, or reset. For Signal, a backend with
   the same API is not sufficient: an existing profile needs its original key.
4. **Login and sandboxed apps.** Qualify manual unlock first. Review a
   separate PAM opt-in with failure-safe login, multiple sessions, autologin,
   and password changes before installing any hook. Treat the Flatpak Secret
   portal as a distinct compatibility gate; do not grant blanket bus access.
5. **One Settings entry.** Add provider status and explicit setup next to
   the Keys & Certificates tools. Surface agent loading and certificate
   inventory without making the app-secrets daemon own the SSH agent or the
   system trust store.

Until these gates pass, do not use the fixture with real secrets or present it
as a replacement for the user's existing keyring.
