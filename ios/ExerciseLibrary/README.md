# Exercise pictures and steps

These files are **not** under OpenCircuit's licence. They come from
[Open Exercises 3D](https://github.com/yupipi93/open-exercises-3d) at commit
[`2e71b32c9f78c1c9302772638204fbfafae1e86c`](https://github.com/yupipi93/open-exercises-3d/tree/2e71b32c9f78c1c9302772638204fbfafae1e86c)
and are shared under [CC BY-SA 4.0](LICENSE). Some step texts are under CC BY-SA 3.0 or MIT, as the upstream collection
records; each exercise names its licence in `stepsLicense`, and the licence texts are in [LICENSES](LICENSES).
[SOURCES.md](SOURCES.md) and [AUTHORS.md](AUTHORS.md) are upstream's, unchanged, and name every source and author.

Credit line shown in the app: "From Open Exercises 3D, under the CC BY-SA 4.0 licence, not the app's licence.
Some texts were changed by OpenCircuit."

## What is here

- `art/`: 176 WebP files for 90 exercises, a still (`-still.webp`) and, for all but the four holds, an animation
  (`-animation.webp`). Byte-identical to upstream: never re-encoded, cropped or resized. `shasum -a 256` of every file
  matches the upstream commit.
- `bank.json`: the 90 exercises the workout builder uses. Ids, names, worked muscles and steps come from upstream.
  OpenCircuit added its own tags (`slot`, `gear`, `skipFor`, `family`, `level`, `perSide`, `hold`); where they differ from
  upstream's equipment or muscle tags, ours are the ones the app uses.

## What OpenCircuit changed

The changes below are adaptations, shared under the same CC BY-SA 4.0 licence.

- `name` (English) and `names` (de, es, fr, it, pt-BR): plain gym names chosen by OpenCircuit, starting from upstream's.
  Upstream's own name is kept in `upstreamName`.
- Upstream's `pt` texts ship as Brazilian Portuguese (pt-BR).
- Step texts, each marked in its exercise's `stepsChanged`:

| Exercise | Name | Change |
|---|---|---|
| `wger-203` | Goblet squat | dropped the "repeat for the desired number" line |
| `wger-371` | Leg press | "safety catches" reworded as "stop handles" in every language by OpenCircuit |
| `everkinetic-870` | Hack squat | "safety catches" reworded as "stop handles" in every language by OpenCircuit |
| `wger-1734` | Kettlebell lunge | rewritten; de, es, fr, it and pt-BR translated from the English by OpenCircuit |
| `wger-1652` | Dumbbell Romanian deadlift | dropped the "repeat for the desired number" line |
| `wger-1642` | Dumbbell hip thrust | rewritten; de, es, fr, it and pt-BR translated from the English by OpenCircuit |
| `wger-1003` | Kettlebell deadlift | rewritten; de, es, fr, it and pt-BR translated from the English by OpenCircuit |
| `everkinetic-474` | Seated leg curl | dropped the "repeat for the desired number" line |
| `wger-1613` | Band glute kickback | pt-BR wording corrected by OpenCircuit |
| `wger-1551` | Push-up | dropped the "repeat for the desired number" line |
| `wger-75` | Dumbbell bench press | dropped the "repeat for the desired number" line |
| `wger-238` | Dumbbell fly | dropped the "repeat for the desired number" line |
| `wger-538` | Incline barbell press | dropped the "repeat for the desired number" line |
| `wger-323` | Cable crossover | rewritten; de, es, fr, it and pt-BR translated from the English by OpenCircuit |
| `wger-81` | Dumbbell row | dropped the "repeat for the desired number" line |
| `wger-1117` | Seated cable row | rewritten; de, es, fr, it and pt-BR translated from the English by OpenCircuit |
| `wger-1198` | Inverted row | dropped the "repeat for the desired number" line; pt-BR wording corrected by OpenCircuit |
| `everkinetic-96` | Band pull-apart | rewritten; de, es, fr, it and pt-BR translated from the English by OpenCircuit |
| `wger-152` | Chin-up | dropped the "repeat for the desired number" line |
| `wger-92` | Dumbbell curl | dropped the "repeat for the desired number" line |
| `wger-91` | Barbell curl | rewritten; de, es, fr, it and pt-BR translated from the English by OpenCircuit |
| `wger-1620` | Seated dumbbell calf raise | dropped the "repeat for the desired number" line |
| `wger-458` | Plank | rewritten; de, es, fr, it and pt-BR translated from the English by OpenCircuit |
| `wger-1572` | Bird dog | pt-BR wording corrected by OpenCircuit |
| `wger-167` | Crunch | rewritten; de, es, fr, it and pt-BR translated from the English by OpenCircuit |
| `wger-246` | Lying triceps extension | pt-BR wording corrected by OpenCircuit |
| `everkinetic-946` | Dumbbell kickback | rewritten; de, es, fr, it and pt-BR translated from the English by OpenCircuit |
| `everkinetic-910` | Bench dip | rewritten; de, es, fr, it and pt-BR translated from the English by OpenCircuit |
| `wger-1733` | Wall sit | rewritten; de, es, fr, it and pt-BR translated from the English by OpenCircuit |
