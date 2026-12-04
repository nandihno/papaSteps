# Health route check performance

The automatic Health workout catch-up checks whether candidate imported walks
still need a route. The previous check accessed every Health-linked walk's
`trackPoints` relationship before filtering to the current candidates. A
Time Profiler recording on a physical iPhone showed repeated multi-second
main-thread hangs during that relationship access.

The repository looks up only candidate workout IDs. Imported routes store
their point counts with the walk; a positive count avoids querying the point
table. For a zero count, the repository checks for at most one related point
to accommodate older records whose counts may be missing. The automatic
importer checks routes only for already-imported workouts within the route
sync window. The catch-up window, serialized Health notifications, route
backfill, and saved data are unchanged.

Validation: the repository and automatic-import simulator tests cover the
disk-backed existence query, requested and unrelated workouts, existing
routes, local walks, and late-arriving route backfill. A fresh Time Profiler
recording after the first change showed shorter pauses, with the route check
still present in the main-thread samples. Another recording on the original
device and data is needed to measure the count-based fast path.
