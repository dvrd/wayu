# Recovery and key fingerprints

**Design proposal only.** Wayu still reads and writes the existing
[version 1 and 2 formats](config-reference.md#multi-machine-secrets-experimental).
The proposed version 3 needs independent review before implementation.
The [review brief](security-review.md) describes the relevant boundaries.

## What to authenticate

The current recovery passphrase opens an identity. The store supplies a
separate stanza containing the data key. With version 2, installing a new
or different key also requires the fingerprint saved offline or reported
by a trusted machine's `secrets recipient list`, plus `--yes`.

For version 3, **seal the data key directly under the recovery passphrase**.
Keep the existing library implementations of Argon2id and
ChaCha20-Poly1305. Remove the intermediate recovery identity for new
entries. This choice has a cost. A rotation that preserves recovery must
ask for the passphrase again. No machine should store a reusable recovery
key to avoid that prompt.

| Part | Proposed requirement |
|---|---|
| Store | A random immutable store ID and a generation counter advanced on each data-key rotation |
| Recovery entry | A versioned suite identifier, fixed Argon2id parameters, fresh random salt, fresh nonce, encrypted data key and authentication tag |
| Associated data | A dedicated recovery label, format and suite versions, store ID, generation, data key fingerprint, KDF parameters and salt. Specify a single length-delimited binary encoding with fixed integer widths before implementation. JSON formatting must have no effect. |
| Local backend | The verified store ID, latest accepted generation, pinned data key and existing bounded recipient and key history. Keep this record outside the synced files. |
| Resource limits | Validate the version, suite, encoded lengths, recipient count, file limits and exact parameter allowlist before allocating KDF memory. Reject duplicate or unknown fields. |

## Public fingerprint

Use a 32-byte HKDF-SHA256 output for version 3 with the existing
`wayu/secrets/key-id` label. Encode all 64 lowercase hexadecimal digits in
the store, CLI arguments and JSON. Human output may group the digits for
reading, provided copying the displayed value works. Reject partial
comparisons. Keep the 16-digit version 2 form only for version 2 operations
and explicitly tagged historical records. Derive a new fingerprint from a
verified key, never by padding a short identifier.

`recipient list` reports the local pin. A separate diagnostic can identify
a disagreement with the file. Continue to require independent confirmation
and `--yes` for an unpinned or changed recovery key. A new machine needs a
trusted record of the current fingerprint to distinguish an older valid
copy from the current one.

## Command behavior

1. **Read** the store and local pin, capturing a consistent snapshot.
   Release the configuration lock before terminal input and key derivation.
   No recovery prompts belong in shell startup, list views or dry runs.
2. **Prepare** a new entry with a fresh salt and nonce, or open the existing
   entry with the supplied passphrase. Use the library's authenticated
   open operation. Keep the result in memory only, and wipe the passphrase,
   derived key and temporary plaintext on every exit path.
3. **Verify** the recovered key against the authenticated metadata, local
   store ID, generation history, trusted fingerprint, every recipient stanza
   and every encrypted value. Reject rollback, a conflicting key for the
   same generation or any verification failure before updating a pin.
4. **Commit** only under the lock and after checking both the store and
   backend still match the snapshot. Use the existing backed-up, staged
   rekey workflow. Read back the backend item, verify the published file,
   then invalidate plaintext caches. Preserve a recoverable copy until
   both sides verify.

`rekey` and `recipient rm` must verify the old recovery entry before
sealing the new data key. If input is unavailable, exit without changing
anything. `recovery rm --yes` on an already trusted machine can explicitly
drop recovery and rotate without the old passphrase. Replacing the
passphrase follows that same removal and rotation step. A backup restore
preserves the current trusted header and generation.

## Compatibility and tests

Follow the [stability contract](STABILITY.md). Leave single-machine
version 1 stores alone. Ship a version 2 reader alongside any version 3
writer. Migrate automatically on an authorized write when all required
inputs are available. A version 2 recovery entry needs its passphrase
and the independently verified data key. Preserve the old file and its
reader until a recovery operation supplies those inputs. Do not prompt
from unrelated commands or silently disable recovery. Back up first,
verify the migrated store and key record, and print a one-time notice.
Retain typed version 2 history for rollback checks. Older clients must
refuse an unknown version without rewriting it.

Before shipping, use synthetic fixtures for both old formats, with and
without recovery. Exercise recipient removal, rotation, recovery removal,
a new machine, a missing passphrase, wrong or stale fingerprints, changed
metadata, concurrent writers and interruptions at each publication step.
Check the full local-history size against every backend limit. Verify that
failures preserve the last usable store and pin, and that no passphrase,
key or decrypted value appears in arguments, diagnostics or test logs.
