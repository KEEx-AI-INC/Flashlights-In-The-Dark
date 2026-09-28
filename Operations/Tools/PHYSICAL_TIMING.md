# Physical timing checker

`analyze_physical_timing.py` checks complete, anonymous **physical recordings**, not
network ACKs, dispatch logs, simulator timings, or native playback callbacks.
No physical measurements ship with this tool. Unit-test fixtures are explicitly
synthetic and can never produce an acceptance pass.

```sh
python3 Operations/Tools/analyze_physical_timing.py /path/to/capture.json --preset section
python3 -m unittest discover -s Operations/Tools -p 'test_analyze_physical_timing.py' -v
```

The command only reads the input and prints a JSON report. Exit codes are `0` for
passing the declared captured cohort, `1` for a valid but nonpassing, insufficient,
or synthetic dataset, and `2` for invalid data. It does not certify a show, phone
fleet, router, audio package, or the recording's authenticity.

## Capture requirements and JSON fields

Declare the cohort and trial IDs **before capture**. Use a test cue that produces
both visible light and identifiable sound on every declared phone. Do not use a
production cue's intentional blackout or silence as an absent onset. Capture the
actual GO-button action with a physical marker, the phone light via video or
photodiode, and each phone's sound via microphone. Each sound onset must be
attributable to its phone; a summed room microphone alone may not distinguish
them. All timestamps must share one calibrated capture timeline in milliseconds,
including known camera/audio synchronization and propagation delays. Record the
capture method, uncertainty, alignment, and microphone distances with the source
recording; this tool does not estimate or correct them.

The input is one JSON object with these required fields:

| Field | Value |
| --- | --- |
| `schemaVersion` | Integer `1` |
| `evidenceType` | `"physical_capture"` |
| `triggerSource` | `"physical_button_marker"` |
| `timestampUnit` | `"ms"` |
| `timebaseId` | Nonempty anonymous capture-clock label |
| `captureMethod`, `captureReference` | Nonempty description and reference to the retained recording; no performer/device identifiers |
| `expectedSlots` | Unique positive anonymous slot numbers |
| `expectedTrialIds` | Unique anonymous trial labels; declare every attempted trial |
| `trials` | One trial object for every declared trial label, with no extras |

Optional `syntheticFixture: true` permanently disables acceptance for software
fixtures. Never relabel synthetic data as physical evidence.

Each trial object requires `trialId`, matching `timebaseId`, finite nonnegative
`triggerAtMs`, integer nonnegative `duplicateOutputCount` and
`postStopOutputCount`, and `observations`. Observe the full defined trial and
post-STOP window to establish those counts; zero must be measured, not assumed.
Each trial's physical trigger timestamp must be unique. Capture protocols should
include STOP during pending and active output; this tool checks the supplied
counts, not whether enough stop scenarios were exercised.

Each observation requires `slot`, `modality` (`"light"` or `"sound"`), matching
`timebaseId`, `onsetAtMs`, and `source`: `"video_or_photodiode"` for light or
`"microphone"` for sound. Every expected slot must have exactly one first onset
for each modality in every trial. Onsets cannot precede their trigger. Additional
physical outputs belong in the duplicate/post-STOP counters, not extra first-onset
rows. Repeated JSON keys, missing/duplicate observations, missing trials, nonfinite
values, mixed clocks, and software-only sources invalidate the entire dataset.

Do not omit a failed, missed, or ambiguous onset to improve a percentile. Retain
the attempted trial and source record; the missing observation makes this dataset
invalid for timing acceptance. A rerun is a new declared capture, not a replacement
for an inconvenient row. Keep private recordings and one-off capture JSON outside
the committed repository.

## Calculation and acceptance scope

For light and sound **separately**, latency is physical onset minus physical GO
marker. The latency p95 uses all declared phone/trial observations, equally
weighted because every trial must contain the same cohort. Within each trial,
phone spread is latest minus earliest onset for that modality; the spread p95 is
then calculated across those per-trial spreads. Percentiles use nearest rank:
sort the values and select the one-based rank `ceil(0.95 × N)`.

| Preset | p95 GO-to-onset | p95 per-trial phone spread |
| --- | --- | --- |
| `section` (default) | ≤200 ms for each modality | ≤40 ms for each modality |
| `premiere` | ≤100 ms for each modality | ≤30 ms for each modality |

Both modalities must pass both p95 gates, with **zero duplicate and post-STOP
outputs**. Maximums and outlier counts remain visible as advisories; they do not
silently replace the agreed p95 gates.

Acceptance requires at least two phones and **100 complete trials**. The 100-trial
minimum is our engineering sampling convention, not a statistical-confidence
claim or composer approval. `--min-trials` exposes an exploration target; lowering
it never waives the standard 100-trial acceptance minimum. Raising it strengthens
the sample requirement. Reports with fewer phones/trials remain exploratory even
if timing thresholds pass. A pass applies only to the declared captured cohort
under the documented conditions, not automatically to 36 phones or a performance.
