# iCloud sync implementation

Status: the app maintains a separate, local completed-walk staging store. iCloud
sync is not enabled; the staging store is a local mirror, not a backup.

## Scope

Sync completed walks and their routes between devices using the same iCloud
account. Active and interrupted walks, checkpoints, and recovery remain local
to the recording device. Sync is asynchronous and the app must remain usable
offline. Settings and Apple Health data are outside this first scope.

## Architecture work still required

The existing `WalkRecord` model contains both completed and recoverable walks.
Enabling CloudKit on that store would also upload drafts and checkpoints. The
separate `CompletedWalkStagingStore` accepts completed records only and copies
their persisted walk fields and route to a versioned payload without recovery
state or checkpoints. The live repository stages completed walks and updates;
launch and foreground reconciliation backfill existing history and remove stale
copies. Individual and bulk deletion remove staged copies first; retention also
removes expired staged copies. If the staging store cannot be opened, recording
continues locally, but deletion and retention wait until the staged data can be
removed safely. Staging failures are logged and retried on the next foreground
reconciliation.

This local mirror is not a bidirectional sync implementation. Before enabling
CloudKit, define how local records are exported and reconciled with incoming
changes. Avoid running two independent writers against the same store. The sync model needs a
CloudKit-compatible schema, including optional relationships and no uniqueness
constraints; required attributes need CloudKit-compatible defaults or optional
values. Verify the actual schema against a CloudKit-backed container. Assess
route payload size, storage costs, and partial-update behavior before adopting
this representation for sync.

The transport-independent `CompletedWalkSyncReconciler` and a separate local
`CompletedWalkSyncLedger` provide a first reconciliation boundary. They union
known candidates and deletion identities, reject unsupported formats, enforce
the supplied retention cutoff, and keep deletion identities when offline copies
are replayed. Walk IDs and Health workout IDs connect known aliases. Ambiguous
versions and independently imported copies are kept as conflicts; none is
silently selected or discarded. The ledger stores reconciliation state in one
local transaction and survives reopening. Individual deletion, Delete All, and
retention now write a local deletion intent before changing the source store.
Afterward, the journal checks the committed source store and creates markers
only for completed walks that are actually absent. Pending operations are
checked again on startup or foreground after an interruption; committing the
same marker twice is safe. Retention deletes only the IDs covered by its intent.
Drafts are not recorded in the deletion ledger. Markers contain walk and,
when available, Health workout identifiers, but no route or measurement data.
Apple Health catch-up and manual import consult confirmed and pending deletion
identifiers. They do not recreate a deleted papaSteps walk; the underlying
Apple Health workout is unchanged. The manual import screen identifies these
workouts as deleted and does not currently offer restoration. A final repository
check also prevents an in-flight Health fetch from restoring a walk deleted
while that fetch was running. If an intent is cancelled because the source walk
still exists, its temporary suppression is removed.

The `IncomingCompletedWalkApplier` now provides a local receive boundary. It
reconciles incoming completed walks against local walks and deletion markers,
persists incoming markers before deleting local completed walks, and inserts
unambiguous new walks with their route and Health metadata. It protects drafts,
refuses route-point identity collisions, and reports ambiguous versions instead
of overwriting them. Replaying a batch or an interrupted deletion is safe.
Incoming payloads and conflicts are not stored in the ledger: a future transport
must retain and replay them until application and conflict resolution succeed.
The receiver has no remote transport or History refresh wiring yet, so the
running app does not receive or apply cross-device changes. Deletions completed
before the journal was introduced cannot be reconstructed from local history.

Before connecting this ledger to CloudKit, test the journal and receiver under
real device interruptions and define remote acknowledgement and marker
retention. Wire History and Progress refresh after application. Define safe
conflict resolution, explicit cross-device restoration, and cross-device
delete-all semantics, including records unknown to the deleting device. A ledger
containing candidates also contains sensitive walk and route data and must be
covered by deletion, retention, and account-change handling. The current merge
requires the caller to supply an appropriate consistent retention cutoff; it
does not establish a shared clock or calendar policy across devices.

Identity and reconciliation need further handling. A walk ID identifies a
papaSteps recording; an Apple Health workout UUID identifies an imported Health
workout. Imports on different devices can race, so a local existence check alone
cannot ensure uniqueness. Define deterministic reconciliation that preserves
routes and enrichment when duplicates arrive, and test simultaneous imports,
retries, edits, and deletions. Route point IDs also need duplicate-safe handling.

Design cross-device deletion propagation before enabling CloudKit. Completed records are
currently pruned after five calendar months; a sync design must preserve that
policy and prevent old or manually deleted records from reappearing after an
offline device reconnects. Drafts and Health data remain protected by the
existing retention policy. Sync is not a permanent archive or backup.

Add the iCloud/CloudKit and remote-notification capabilities only when the
container and signing configuration are ready. Provide a clear account and sync
state, handle unavailable iCloud and storage, and keep local recording working.
The deployment environment and CloudKit schema must be configured and tested
before release.

## Acceptance checks

- Preserve existing local walks, routes, and recoverable drafts through upgrade.
- Verify completed walks, route points, updates, and deletions on two devices.
- Exercise offline edits, reconnects, simultaneous Health imports, and retries.
- Verify that active and interrupted walks never leave their recording device.
- Verify the five-month cutoff and prevent resurrection after offline deletion.
- Check iCloud sign-out, account changes, storage limits, and local-only use.
- Test realistic route sizes, background delivery, and delayed synchronization.
