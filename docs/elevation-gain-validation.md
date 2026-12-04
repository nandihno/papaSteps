# Elevation gain correction

## Round 1 — 7 September 2026

### Findings

The live barometer path was present, but elevation remained nil (a dash) unless a relative-altitude sample arrived. The route-altitude fallback specified in §6.4 was missing. The ascent filter also reset its reference when the same four-second freshness window used for moving time expired, losing small climbs between irregular movement callbacks.

The code findings do not establish why the user's iPhone supplied no usable barometer readings. Device permission, sensor delivery, and background behavior still require an on-device check.

### Changes and boundaries

- Add filtered GPS fallback for missing, failed, or stale barometer input. Require accepted precise route points, finite altitude, positive vertical accuracy of at most 10 m, and plausible vertical movement. The GPS change threshold is the larger of 3 m and twice the reference/current uncertainty.
- Accumulate positive elevation changes only; descents never subtract previously gained metres. Retain smoothing and hysteresis. Use bounded 30-second elevation movement evidence and corroborating motion classifications so slow stairs do not depend on usable horizontal GPS speed. Rebase during stationary/paused samples to prevent the filter carrying drift into a later climb.
- Retain one total across source changes and reset source baselines so there is no double counting. Rebase across gaps and recovery; no ascent is invented for unobserved periods.
- Save GPS-derived gain in completed walks and recoverable drafts, with an optional checkpoint flag that remains compatible with old JSON. Existing SwiftData models and migrations remain unchanged. Live recording and History identify GPS fallback as estimated; stored values remain metres, with the existing metric/imperial display preference.
- Existing saved walks are not recalculated. Apple Health imports are outside this live-recording change.

### Automated validation

`ElevationGainTests` covers default-filter slow climbs with 15-second step callbacks, activity-only stairs, stationary drift/noise, unavailable/silent/stale barometers, downhill sections, source switching, invalid/nonmonotonic samples, GPS accuracy/noise/jump rejection, pauses, gaps, draft persistence, recovery, final saving, and old checkpoint decoding.

Verified on 7 September 2026:

- Full `papaStepsTests` suite passed: 131 test definitions, 135 runs including parameterized cases, zero failures, on the iPhone 17 Pro simulator with iOS 26.5.
- Unsigned Release build passed for generic iOS Simulator, including the Live Activity extension.
- `git diff --check` passed.

## Round 2 — 9 September 2026

Round 1 shipped untested on hardware. A real hilly walk, phone locked in a pocket, reported a dash for the whole walk. That reading is what identified the cause.

### Findings

**A dash means the gain was `nil`, so no relative-altitude sample ever reached the engine.** The accumulation logic Round 1 corrected never ran at all. Three defects were found, the first of which explains the symptom.

1. **Ascent was gated on movement evidence that does not exist in a pocket.** `hasElevationMovementEvidence` required a step change or usable GPS walking speed within 30 seconds. Step evidence is carried by live `CMPedometer` callbacks, which stop arriving once the process is suspended — the codebase already knew this, which is why `reconstructMovingTime` rebuilds moving time from `queryPedometerData` after the fact. Elevation had no such rebuild. When the window lapsed, every barometer sample rebased the reference:

   ```swift
   guard !isPaused, hasElevationMovementEvidence(at: sample.timestamp) else {
       filteredRelativeAltitude = sample.relativeAltitude
       relativeAltitudeReference = sample.relativeAltitude   // climb discarded
       return snapshot(at: date)
   }
   ```

   The only signal that could keep the gate open was GPS speed, which is exactly what fails under tree cover and between buildings. Treating absence of evidence as evidence of a stop was the error.

2. **`hasLocationElevationSample` was never cleared.** One GPS-altitude sample taken while the barometer warmed up pinned the whole walk to `altitudeSource = .location`, `altitudeQuality = .degraded`, and the "Estimated from GPS" label, however well the barometer worked afterwards.

3. **A blocked barometer reported as absent hardware.** With Motion & Fitness denied, `CMAltimeter.isRelativeAltitudeAvailable()` returns false and the client said "Relative altitude is not supported on this device" — sending the user to look for the wrong fix, and violating the three-state requirement of §5.3.

### Changes and boundaries

- Replace the movement-evidence gate with `isKnownStationary`: rebase only on an explicit pause or a medium/high-confidence stationary/cycling/automotive classification that no newer step or walking-speed fix has superseded. Because `CMMotionActivityManager` reports only on change, a stop stands until movement supersedes it instead of ageing out on a timer. Smoothing and the 1 m ascent hysteresis are unchanged and still carry drift rejection.
- Add `CMPedometer` flights climbed as a supplementary source, queried over the whole walk at finalization beside the existing moving-time reconstruction. This is the only ascent evidence that survives suspension. It is credited at 3 m per flight and used **only** when it exceeds what the live sources observed, so it can rescue a pocketed walk without ever lowering a good barometric total. Zero floors never fabricate a gain.
- Clear the GPS baseline and its approximate marking when a barometer sample arrives, keeping ascent already credited so nothing is counted twice.
- Report why relative altitude is unavailable: denied/undetermined Motion & Fitness, absent barometer, or a stream that stopped.
- Live recording distinguishes "Estimated from GPS" from "Estimated from flights climbed". History shows the existing "Approximate" quality for the floors case; no SwiftData model or migration changed, and no stored walk is recalculated.

### Automated validation

Round 1 coverage retained. Added to `ElevationGainTests`:

- `pocketedClimbKeepsAccumulatingAfterLiveStepCallbacksStop` — one step callback, then 120 s of barometer samples with no further movement evidence. Confirmed to **fail** against the Round 1 gate (recovering ~15 m of a 60 m climb) and pass after the change.
- `floorsRecoverAscentWhenNoAltitudeSampleEverArrives` — the reported symptom: gain is nil until floors arrive, then 24 flights read as 72 m, estimated and degraded.
- `floorsDoNotOverrideALargerObservedTotal` and `zeroFloorsNeverFabricateAGainForAFlatWalk` — floors stay supplementary.
- `returningBarometerStopsMarkingTheWalkAsEstimatedFromGPS` — source and quality are reclaimed without double counting.
- `liveFloorsHealTheTileWithoutWaitingForFinalization` — pedometer data is cumulative from the walk's start whether live or queried, so the tile recovers on the next callback after a pocketed stretch.
- `stationaryPressureDriftAndSmallNoiseDoNotBecomeAscent` (existing) still passes and now guards the looser gate: it runs 70 s past the stop classification, well beyond the old 30-second window.

Verified on 9 September 2026, iPhone 17 Pro simulator:

- Full `papaStepsTests` suite passed, zero failures.
- Unsigned Release build passed for generic iOS Simulator, including the Live Activity extension.
- `git diff --check` passed.

## Round 3 — 9 September 2026

Rounds 1 and 2 both worked on live recording. They were aimed at the wrong path. Walks reach this user's History by being recorded on an **Apple Watch Ultra** and imported from Apple Health; papaSteps' own sensors never run for them, so nothing in Rounds 1 or 2 could have changed what that walk displayed.

### Findings

`SwiftDataWalkRepository.importHealthWorkout` set `altitudeQuality = .unavailable` and never assigned `elevationGain` at all. `LiveHealthCapabilityClient.healthWalkingWorkout(from:)` never read the workout's elevation metadata, and `HealthWalkingWorkout` had nowhere to put it. Every imported walk was therefore guaranteed to show a dash, on every device, regardless of what the watch measured. This is the defect that produced the reported symptom.

`HKMetadataKeyElevationAscended` is the value Apple Fitness labels Elevation Gain. It is written by the recording device from its own barometer and is present on Watch walking workouts.

A second gap: nothing re-imports a walk that already has its route, so walks already in History would have kept their dash even after the read was added.

### Changes and boundaries

- Add `elevationAscendedMeters` to `HealthWalkingWorkout` and read `HKMetadataKeyElevationAscended` from the workout, checking `is(compatibleWith: .meter())` rather than assuming the unit — asking an incompatible `HKQuantity` for metres traps.
- On import, store it as the walk's elevation gain with `altitudeSource = .barometer` and `altitudeQuality = .good`. The watch measured it; it is not an estimate made here, and History must not label it "Estimated from GPS" the way a route-derived figure would be.
- Repair walks imported before this existed. Re-import fills in a missing gain in place, and the auto-importer now re-imports a walk whose stored gain is missing *and* whose workout reports one. Each drops out of scope once repaired; a workout with no ascent metadata is never retried. A repair refreshes History without being counted or announced as an import, and skips re-enrichment.
- Absent metadata still yields no gain. Nothing is derived from duration or distance, and no route-derived fallback was added for imported walks — that would be an estimate competing with a figure Apple already computed.
- No SwiftData model or migration changed.

### Automated validation

- `watchWorkoutElevationGainIsImportedAsRecordedNotAsAnEstimate` — an imported watch walk stores the ascent as barometric and good.
- `reimportRepairsAWalkStoredBeforeElevationWasRead` — a walk stored without gain is repaired in place, not duplicated.
- `workoutWithoutElevationMetadataNeverFabricatesAGain`
- `walkImportedWithoutElevationIsRepairedOnALaterPass` — the auto-importer repairs an existing routed walk and does not count it as an import.
- `workoutWithoutElevationIsNotRetriedForever` — asserts the import request count is unchanged by a second pass.

Full `papaStepsTests` suite passed and unsigned Release build succeeded on the iPhone 17 Pro simulator; `git diff --check` clean.

### What this does not cover

Rounds 1 and 2 remain relevant only to walks recorded in papaSteps itself. Their physical-iPhone checks below are still unverified and still worth doing before relying on live recording, but they are not on the path for a watch-recorded walk.

### Physical iPhone checks still required

Simulator tests cannot verify sensor delivery, background behaviour, or altitude accuracy. None of the following is verified.

0. **Import path (the one that matters for watch walks).** Record a hilly walk on the watch, let it sync, and open it in papaSteps. Elevation gain must match Apple Fitness for the same workout and read as good quality, not "Estimated from GPS". Then check an older imported walk: recent ones should repair themselves on the next auto-import pass, and any walk repairs if re-imported manually.

1. **Confirm the sensor is reachable first.** In a Debug build, open Settings → sensor diagnostics and read the *Relative altitude* row. If it is not available, nothing below will work; grant Motion & Fitness and re-check. This is the single check Round 1 should have started with.
2. Repeat the failing walk: a hill, phone locked in a pocket. Elevation gain must now be non-nil and plausible. Note whether the detail says Live, Estimated from GPS, or Estimated from flights climbed.
3. Compare the finished walk against the same route in Apple Fitness. Expect the barometric total to be close; expect a floors-derived total to be coarse and quantised to 3 m steps.
4. Walk a known stair flight with the screen on, then repeat with it locked. The two totals should be comparable — that is the specific regression Round 1 missed.
5. Descend to the starting height: the total must not decrease.
6. Stand still for several minutes without pausing, and separately pause, change height, and resume. Neither should add gain. The loosened gate now relies on the stationary classification arriving; if drift appears here, the hysteresis band is the thing to raise.
7. Test with no barometer data at all (Motion & Fitness off): the dash must now be accompanied by "Motion & Fitness access is off", not a hardware claim.

Apple documents [relative altitude delivery](https://developer.apple.com/documentation/coremotion/cmaltimeter/startrelativealtitudeupdates(to:withhandler:)), [floors ascended](https://developer.apple.com/documentation/coremotion/cmpedometerdata/floorsascended), and [GPS vertical uncertainty](https://developer.apple.com/documentation/corelocation/cllocation/verticalaccuracy). The 3 m per flight figure and the fallback thresholds above are application policy, not Apple accuracy guarantees.
