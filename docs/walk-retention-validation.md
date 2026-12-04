# Walk retention validation

Completed walks are eligible for deletion when their end time is strictly
older than five calendar months, calculated in the device's current calendar
and time zone. Cleanup runs on launch and foreground using a separate
SwiftData context. It deletes local papaSteps and imported Health walks and
their route points; it does not delete Apple Health workouts or unfinished
and interrupted records. History and Progress refresh when records are removed.
The database file may retain freed space for reuse.

The iOS simulator tests exercise a disk-backed store, local and imported
walks, the exact cutoff, drafts, interrupted records, cascading route-point
deletion, the main repository's view after background deletion, repeated
cleanup, and a month-end cutoff. Repository, History, manual Health import,
and automatic Health import regression tests also passed.

Physical-device validation with representative existing data is pending.
Installing and opening the updated app on a device will permanently remove
eligible local walks on the next cleanup; walks with no Apple Health copy will
not be recoverable through Health.
