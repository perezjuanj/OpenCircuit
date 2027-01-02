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

- `art/`: 202 WebP files for 103 exercises, a still (`-still.webp`) and, for all but the four holds, an animation
  (`-animation.webp`). Byte-identical to upstream: never re-encoded, cropped or resized. `shasum -a 256` of every file
  matches the upstream commit.
- `bank.json`: the 103 exercises the workout builder uses. Ids, names, worked muscles and steps come from upstream.
  OpenCircuit added its own tags (`slot`, `gear`, `skipFor`, `family`, `level`, `kind`, `perSide`, `hold`); where they
  differ from upstream's equipment or muscle tags, ours are the ones the app uses.

## What OpenCircuit changed

The changes below are adaptations, shared under the same CC BY-SA 4.0 licence.

- `name` (English) and `names` (de, es, fr, it, pt-BR): plain gym names chosen by OpenCircuit, starting from upstream's.
  Upstream's own name is kept in `upstreamName`.
- Upstream's `pt` texts ship as Brazilian Portuguese (pt-BR).
- Step texts, each marked in its exercise's `stepsChanged`:

| Exercise | Name | Change |
|---|---|---|
| `wger-1951` | Bodyweight squat | fr steps rewritten in the vous form by OpenCircuit |
| `wger-977` | Box squat | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-203` | Goblet squat | dropped the "repeat for the desired number" line; fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-1640` | Dumbbell front squat | fr steps rewritten in the vous form by OpenCircuit |
| `everkinetic-485` | Barbell back squat | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-257` | Barbell front squat | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-371` | Leg press | "safety catches" reworded as "stop handles" in every language by OpenCircuit; fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-369` | Leg extension | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `everkinetic-870` | Hack squat | "safety catches" reworded as "stop handles" in every language by OpenCircuit; fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-999` | Reverse lunge | fr steps rewritten in the vous form by OpenCircuit |
| `wger-1651` | Dumbbell reverse lunge | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit; it wording corrected by OpenCircuit |
| `wger-206` | Dumbbell walking lunge | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-1706` | Dumbbell Bulgarian split squat | fr steps rewritten in the vous form by OpenCircuit; it wording corrected by OpenCircuit |
| `everkinetic-888` | Dumbbell step-up | fr steps rewritten in the vous form by OpenCircuit |
| `wger-1734` | Kettlebell lunge | rewritten; de, es, fr, it and pt-BR translated from the English by OpenCircuit; fr steps rewritten in the vous form by OpenCircuit |
| `everkinetic-879` | Barbell reverse lunge | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit; it wording corrected by OpenCircuit |
| `wger-265` | Glute bridge | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `gw-single-leg-glute-bridge` | Single-leg glute bridge | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-1652` | Dumbbell Romanian deadlift | dropped the "repeat for the desired number" line; fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit; it wording corrected by OpenCircuit |
| `wger-1736` | Single-leg dumbbell deadlift | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit; it wording corrected by OpenCircuit; the "repeat for the desired number" line shortened to its side switch in every language by OpenCircuit |
| `wger-1642` | Dumbbell hip thrust | rewritten; de, es, fr, it and pt-BR translated from the English by OpenCircuit; fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-1088` | Dumbbell sumo deadlift | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-507` | Barbell Romanian deadlift | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit; it wording corrected by OpenCircuit |
| `wger-184` | Barbell deadlift | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-1003` | Kettlebell deadlift | rewritten; de, es, fr, it and pt-BR translated from the English by OpenCircuit; fr steps rewritten in the vous form by OpenCircuit |
| `wger-960` | Kettlebell swing | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit; it wording corrected by OpenCircuit; "repeat the movement for the desired number of repetitions" dropped from the last line in every language by OpenCircuit |
| `gw-machine-hip-thrust` | Machine hip thrust | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-365` | Lying leg curl | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `everkinetic-474` | Seated leg curl | dropped the "repeat for the desired number" line; fr steps rewritten in the vous form by OpenCircuit; it wording corrected by OpenCircuit |
| `wger-1613` | Band glute kickback | pt-BR wording corrected by OpenCircuit; fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-1551` | Push-up | dropped the "repeat for the desired number" line; fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-1086` | Close-grip push-up | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `everkinetic-330` | Feet-up push-up | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-1084` | Dumbbell floor press | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-75` | Dumbbell bench press | dropped the "repeat for the desired number" line; fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-537` | Incline dumbbell press | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-238` | Dumbbell fly | dropped the "repeat for the desired number" line; fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit; it wording corrected by OpenCircuit |
| `wger-73` | Barbell bench press | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-538` | Incline barbell press | dropped the "repeat for the desired number" line; fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit; it wording corrected by OpenCircuit |
| `wger-129` | Machine chest press | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit; it wording corrected by OpenCircuit |
| `wger-323` | Cable crossover | rewritten; de, es, fr, it and pt-BR translated from the English by OpenCircuit; fr steps rewritten in the vous form by OpenCircuit |
| `everkinetic-249` | Band crossover | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-454` | Pike push-up | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-567` | Dumbbell shoulder press | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `everkinetic-167` | One-arm shoulder press | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit; the "repeat for the desired number" line shortened to its side switch in every language by OpenCircuit |
| `wger-1893` | Barbell overhead press | fr steps rewritten in the vous form by OpenCircuit |
| `wger-543` | Machine shoulder press | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-81` | Dumbbell row | dropped the "repeat for the desired number" line; fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-1283` | Chest-supported row | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-83` | Barbell row | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-1117` | Seated cable row | rewritten; de, es, fr, it and pt-BR translated from the English by OpenCircuit; fr steps rewritten in the vous form by OpenCircuit |
| `wger-1725` | Machine row | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-1198` | Inverted row | dropped the "repeat for the desired number" line; pt-BR wording corrected by OpenCircuit; fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit; it wording corrected by OpenCircuit |
| `gw-cable-face-pull` | Cable face pull | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-1732` | Band face pull | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `everkinetic-96` | Band pull-apart | rewritten; de, es, fr, it and pt-BR translated from the English by OpenCircuit; fr steps rewritten in the vous form by OpenCircuit |
| `wger-475` | Pull-up | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-152` | Chin-up | dropped the "repeat for the desired number" line; fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit; it wording corrected by OpenCircuit |
| `gw-neutral-pulldown-upright` | Neutral-grip pulldown | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-684` | Underhand pulldown | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-1726` | Straight-arm pulldown | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-348` | Dumbbell lateral raise | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-487` | Dumbbell rear delt raise | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-1378` | Cable lateral raise | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `everkinetic-395` | Band upright row | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-92` | Dumbbell curl | dropped the "repeat for the desired number" line; fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit; it wording corrected by OpenCircuit |
| `wger-272` | Hammer curl | fr steps rewritten in the vous form by OpenCircuit |
| `wger-91` | Barbell curl | rewritten; de, es, fr, it and pt-BR translated from the English by OpenCircuit; fr steps rewritten in the vous form by OpenCircuit |
| `everkinetic-1012` | Band curl | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit; it wording corrected by OpenCircuit; "for the desired number of repetitions" dropped from the last line, which keeps the arm switch in every language by OpenCircuit |
| `wger-95` | Cable curl | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-1336` | Dumbbell overhead triceps extension | fr steps rewritten in the vous form by OpenCircuit |
| `wger-1900` | Rope pushdown | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-1243` | Calf raise | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-1620` | Seated dumbbell calf raise | dropped the "repeat for the desired number" line; fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-622` | Machine calf raise | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit; it wording corrected by OpenCircuit |
| `everkinetic-1026` | Band calf raise | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-458` | Plank | rewritten; de, es, fr, it and pt-BR translated from the English by OpenCircuit; fr steps rewritten in the vous form by OpenCircuit |
| `wger-580` | Side plank | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `gw-dead-bug-heel-slide` | Dead bug heel slide | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-1572` | Bird dog | pt-BR wording corrected by OpenCircuit; fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-167` | Crunch | rewritten; de, es, fr, it and pt-BR translated from the English by OpenCircuit; fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `everkinetic-1036` | Bicycle crunch | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit; "for the desired number of repetitions" dropped from the last line, which keeps the side switch in every language by OpenCircuit |
| `wger-1091` | Plank shoulder taps | fr steps rewritten in the vous form by OpenCircuit |
| `wger-297` | Hollow hold | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-978` | Hanging knee raise | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-1194` | Pallof press | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-246` | Lying triceps extension | pt-BR wording corrected by OpenCircuit; fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit; it wording corrected by OpenCircuit |
| `everkinetic-946` | Dumbbell kickback | rewritten; de, es, fr, it and pt-BR translated from the English by OpenCircuit; fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `everkinetic-910` | Bench dip | rewritten; de, es, fr, it and pt-BR translated from the English by OpenCircuit; fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-1733` | Wall sit | rewritten; de, es, fr, it and pt-BR translated from the English by OpenCircuit; fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-572` | Dumbbell shrug | dropped the "repeat for the desired number" line; fr steps rewritten in the vous form by OpenCircuit |
| `wger-1227` | Dumbbell rear delt row | fr steps rewritten in the vous form by OpenCircuit |
| `wger-161` | Dumbbell pullover | the cross-bench lie reworded to lying on the bench, matching the picture, in every language by OpenCircuit; fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-202` | Concentration curl | the "repeat for the desired number" line shortened to its side switch in every language by OpenCircuit; fr steps rewritten in the vous form by OpenCircuit; it wording corrected by OpenCircuit |
| `wger-975` | Kettlebell curl | a line switching arms added in every language by OpenCircuit; fr steps rewritten in the vous form by OpenCircuit |
| `wger-636` | Superman | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-256` | Dumbbell front raise | the weights named as dumbbells, matching the picture, in every language by OpenCircuit; fr steps rewritten in the vous form by OpenCircuit |
| `wger-1000` | Floor dip | fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |
| `wger-1392` | Good morning | fr steps rewritten in the vous form by OpenCircuit |
| `gw-single-leg-calf-raise` | Single-leg calf raise | fr steps rewritten in the vous form by OpenCircuit |
| `everkinetic-904` | Band squat | rewritten to the banded squat the picture shows (loop band above the knees); de, es, fr, it and pt-BR translated from the English by OpenCircuit |
| `wger-1641` | Kettlebell single-leg deadlift | fr steps rewritten in the vous form by OpenCircuit |
| `wger-1193` | Russian twist | the hands line names the dumbbell the picture shows, in every language by OpenCircuit; the "desired number" line shortened in every language by OpenCircuit; fr steps rewritten in the vous form by OpenCircuit; es wording adapted to neutral Latin American Spanish by OpenCircuit |