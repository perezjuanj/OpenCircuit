# Third-party notices

OpenCircuit itself is licensed under the PolyForm Noncommercial License 1.0.0 (see [`LICENSE`](../LICENSE)).
The third-party components below keep their own licenses, reproduced here.

## Keyline Icons

The Today dashboard's and onboarding's icons (`ios/OpenCircuit/Assets.xcassets/Keyline/*.imageset`) are unmodified
24×24 stroke SVGs from [Keyline Icons](https://keylineicons.com)
([github.com/keyline-icons/keyline-icons](https://github.com/keyline-icons/keyline-icons), taken at
commit `2dc0f0c`): `activity`, `arrow-down-right`, `arrow-up-right`, `battery` and `plug` (added for
Today's device pill), `bluetooth`, `calendar`, `check`, `chevron-left`, `chevron-right`, `circle`, `circle-alert`,
`circle-check`, `droplet`, `heart`, `info`, `minus`, `lock` (added for the Edit Today sheet, #394), `route`,
`share` (added for the share card, #464; from the `@iconify-json/keyline-icons` 1.2.29 npm package), `sparkles`, `thermometer`, `wind`, plus
`arrow-swap`, `bin`, `copy`, `dumbbell`, `grip-vertical`, `more-horizontal`, `pen` and `shuffle` (added for the workout
builder, #504; from the `@iconify-json/keyline-icons` 1.2.33 npm package, wrapped in a 24×24 `<svg>` without other changes),
and `list`, `pause`, `play`, `skip-forward` and `undo` (added for running a saved workout, #504; same package, wrapped the same way).

```
MIT License

Copyright (c) 2026 Keyline Icons

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## Exercise pictures and steps (CC BY-SA 4.0)

The workout builder's exercise pictures, names and steps (`ios/ExerciseLibrary/`) come from
[Open Exercises 3D](https://github.com/yupipi93/open-exercises-3d) by yupipi93, taken at commit
[`2e71b32c9f78c1c9302772638204fbfafae1e86c`](https://github.com/yupipi93/open-exercises-3d/tree/2e71b32c9f78c1c9302772638204fbfafae1e86c).
They are licensed under the [Creative Commons Attribution-ShareAlike 4.0 International licence](https://creativecommons.org/licenses/by-sa/4.0/)
(some step texts under CC BY-SA 3.0 or MIT, as recorded per exercise), **not** under OpenCircuit's licence.
The pictures are shipped byte-identical to that commit. OpenCircuit changed some names and step texts
(translations, Brazilian Portuguese wording, two rewordings); every change is listed in
[`ios/ExerciseLibrary/README.md`](../ios/ExerciseLibrary/README.md) and marked in `bank.json`. The full licence
text is [`ios/ExerciseLibrary/LICENSE`](../ios/ExerciseLibrary/LICENSE); upstream's own sources and authors
(wger, Everkinetic, exercises-dataset, Z-Anatomy, BodyParts3D) are in `SOURCES.md` and `AUTHORS.md` beside it.

## Liveline

[liveline-swift](https://github.com/ParthJadhav/liveline-swift) (resolved version 0.7.0) draws the live
heart-rate and SpO₂ lines and the per-tab sparklines.

```
MIT License

Copyright (c) 2026 Parth Jadhav

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## huami-token

The Helio Strap's optional in-app key lookup (`ios/OpenCircuitKit/Sources/ZeppAccountKit/`, the "Get the key from my
Zepp account" button) is a Swift port of the Zepp sign-in and device-list requests in
[huami-token](https://codeberg.org/argrento/huami-token) by Kirill Snezhko (`huami_token/zepp.py`,
`constants.py`, `helpers.py` at commit `1b32658`), used with the author's permission.

```
MIT License

Copyright (c) 2020-2025 Kirill Snezhko

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## OpenCircuit before 2026-10-04 (MIT)

OpenCircuit was published under the MIT License until 2026-10-04. Code contributed while the project was
MIT-licensed, including Pravin Sail's and eric-jy-park's, was contributed under these terms, and
copies obtained under them stay under them. The notice as it stood:

```
MIT License

Copyright (c) 2026 Juan Perez

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```
