# Login-time vault unlock (Clint)

## Contract

An optional password login may unlock an existing RediWM vault when the PAM
authentication token also authenticates its encrypted envelope. This is a
convenience feature, not another login authentication mechanism.

* Disabled, biometric, passwordless, autologin, failed or cancelled login:
  leave the vault locked. A missing or damaged vault is never created or
  repaired by this path. A wrong passphrase remains a normal successful
  desktop login with a locked vault.
* Use only PAM's authenticated password token. An arbitrary hidden
  conversation answer is not proof of a password login. Do not repeat
  PAM password entry, keep a second password file, or change the user's
  vault passphrase. No changes to the PAM authentication policy.
* The existing unprivileged Secret Service worker owns the key derivation and
  vault. No password in environment, argv, log, file, shell, compositor or
  D-Bus. Never expose an application-callable password submission method.
* One attempt per verified normal local login; no replay after failure,
  worker restart, session lock or seat loss. Keep normal manual setup,
  manual unlock and lock behavior. Never claim another provider's collection.

## Delivery boundary

The existing rediwm-dm worker owns a single PAM transaction. Its non-greeter
session child starts via a login shell (including user profile code), so a
credential-bearing inherited descriptor on that path is not acceptable.

Use an optional PAM adapter only for the normal password login stack, bound
to that transaction and valid only after successful authentication/account
and session opening. The relay holds at most one bounded token in private
wiped memory, with a short monotonic expiry and cancellation on failure.
An absent token or adapter failure is ignored by the login stack.

Before releasing the token, bind the recipient to the verified original local
login, uid and exact installed Secret Service worker. A private one-shot root-to-worker channel can convey the token directly.
A short-lived, randomly named abstract Unix listener in the original DM
worker is the rendezvous. The session only inherits its non-secret name, not
any socket descriptor or token. The provider creates a fresh private
connection after it has verified its normal login and provider ownership.
The DM checks kernel peer and per-message credentials, live PID and original
session ancestry, and the pinned installed executable inode before sending
on that connection. The token is wiped on success, expiry or retirement.
The worker checks the root broker is its ancestor and disables dumpability
before receiving. The listener and token are not inherited across exec;
the mapped token is also excluded from fork. Do not trust a
caller-supplied PID, session ID or environment variable as identity. Require live peer credentials, the DM's
own session-process relationship, and a verified installed executable.
Prefer a short, deterministic handshake; failure leaves the vault locked.
The worker must already have passed its ordinary verified normal-login and
non-replacing provider ownership checks, and the user's enable setting.
The broker must not read user-controlled configuration as root or log tokens.

The capture adapter receives a private, close-on-exec, nonblocking PAM-worker Unix SEQPACKET pair. PAM
stores a bounded token in locked memory only during the normal auth transaction.
The optional session hook writes the token to that root-only channel after auth
and account success, then wipes it. Only an FD number lives in PAM's private
environment; the DM strips that key before spawning any child. This channel is
never inherited by the session. The DM then holds the token only for the short
worker rendezvous. Capture failure is never a login failure.

The capture and relay fixtures are noninstalled and use synthetic tokens.
The integrated candidate adds optional normal-password entries only to the
packaged Arch profile, with the PAM module installed beside other RediWM
libraries. The user option still defaults off. It is not qualified for
installation until the actual build and live login acceptance; do not enable
it for other PAM profiles until their packaging and login tests pass.

## Qualification

1. Private synthetic encrypted store proof: one attempt, password-only
   provenance, match/mismatch, absent vault, no replay, credential wipe, final
   lifecycle veto. No PAM or live login.
2. Disposable PAM fixture using synthetic passwords: capture only the actual
   token for the normal stack, cancelled/auth/account/session failures,
   autologin and non-password methods, timeout, wrong peer and handoff failure.
   Validate no plaintext in argv/env/files/logs and no inherited secret fd on
   unrelated children. Never depend on the module for successful login.
3. Installed-worker test with the real provider: matching password exposes only
   the already existing synthetic record; mismatch, disabled setting and
   missing token leave it locked and ordinary manual unlock still works.
   Lock, seat loss or worker restart must not re-attempt.
4. Hardware test on the supported normal rediwm-dm login with rollback and
   throwaway credentials/vault. Preserve the accepted Bundle 11 provider and
   other login paths. Only then enable the option in ordinary packages.
