# Sources and licences

The collection is published under [CC BY-SA 4.0](LICENSE) and the scripts under [MIT](LICENSE-CODE). Each text and each
picture also keeps its own author and licence, in `provenance` and `images.credit` of its record. Terms read at each source on 2026-12-29.

| Source | What comes from it | Licence there | What was changed |
|---|---|---|---|
| [wger](https://wger.de) ([code](https://github.com/wger-project/wger)) | 297 exercises: names, descriptions, aliases, notes, muscles, equipment, in 20 languages | CC BY-SA 4.0, CC BY-SA 3.0 or CC0, for each text | HTML removed, blank lines joined. Names of muscles and equipment mapped to one vocabulary |
| [Everkinetic](https://github.com/everkinetic/data), Greg Priday | 225 exercises: names and descriptions in English, muscles, equipment | [CC BY-SA 4.0](https://github.com/everkinetic/data/blob/main/LICENSE.md) | Muscles and equipment mapped to the same vocabulary. Its drawings are not used |
| [exercises-dataset](https://github.com/hasaneyldrm/exercises-dataset), Hasan Emir Yıldırım | Steps in 10 languages for 100 exercises, matched by name | [MIT, for the texts only](https://github.com/hasaneyldrm/exercises-dataset/blob/main/LICENSE). The notice is in [LICENSES](LICENSES/MIT-exercises-dataset.txt) | None. Its pictures and videos belong to Gym visual and are not here |
| [gym-week](#gym-week) | The pictures, the estimates of muscle work, some Spanish names, steps and guides for 138 exercises in Spanish and English, and 27 exercises of its own | CC BY-SA 4.0 | Written with AI help |
| [Z-Anatomy](https://github.com/Z-Anatomy/Models-of-human-anatomy), Gauthier Kervyn | The anatomical model behind the body of the pictures | [CC BY-SA 4.0](https://docs.google.com/document/d/1vEr0rKQdBe8EoU-WrbZ06LeP9Zig0FhvkxwH-zSGHoM/edit) | A closed skin was computed over the muscles, posed, coloured and lit by a program |
| [BodyParts3D](https://dbarchive.biosciencedbc.jp/en/bodyparts3d/desc.html), © The Database Center for Life Science | The scans under Z-Anatomy | [CC BY 4.0](https://dbarchive.biosciencedbc.jp/en/bodyparts3d/lic.html) | As above |
| open-exercises-3d | Machine translations, and steps written where the source has none | CC BY-SA 4.0 | Written by an AI model |

The gallery uses the typeface Bricolage Grotesque, under the [SIL Open Font License](docs/fonts/OFL.txt).

## Muscles

`muscles.primary`, `secondary`, `groups` and `shares` are an estimate of this project, written for gym-week for each movement. They are not a
measurement. The pictures light the muscles from the same numbers. `primary` holds the groups with the highest value and `secondary` the
rest. The tag of wger or Everkinetic is kept apart, in `muscles.source_tag`: it is coarse, and wrong or empty for some exercises. 48 stretches, foam rolling, mobility and cardio exercises have no estimate: their lists are empty, and only the tag is there.

## gym-week

gym-week is the project that drew the pictures and wrote the estimates and guides; it is not published on its own. Since 1.1.0 it also
gives exercises of its own (26 in 1.1.0, 27 since 1.2.0), with ids `gw-<name>` and `origin.source` `gym-week`: names, steps, a short description and a guide in
English and Spanish (`project`, written with AI help), muscles, equipment and links. Their French, German, Italian and Portuguese names
and steps were translated from the English by an AI model (`machine`). Their pictures are made like all the others, from the same posed
model, under the same licence.

## Texts under 3.0 in a 4.0 collection

CC BY-SA 3.0 texts are here unchanged in wording and stay under 3.0: their records say `CC-BY-SA-3.0`, and the licence is in
[LICENSES](LICENSES/CC-BY-SA-3.0.txt). A translation or a rewrite of one is an adaptation, and section 4(b) of
[CC BY-SA 3.0](https://creativecommons.org/licenses/by-sa/3.0/legalcode.en) lets an adaptation go under a later version, here 4.0. Creative Commons
[lists it so](https://creativecommons.org/share-your-work/licensing-considerations/compatible-licenses/). Such a text names the work it adapts in `based_on`.

## Authors

The authors of the wger texts are in [AUTHORS.md](AUTHORS.md) and in each record, including people who edited a text later.
Where wger shows a mail address as the name of an author, only the part before the @ is kept. Whoever wants another name, or none, can open an issue.

## What was left out

- 29 descriptions of 5 exercises that wger credits to bodybuilding.com, ExRx or Mike Mentzer: a user of wger cannot license the words of those publishers.
- Steps of exercises-dataset that were matched to an exercise they do not describe (41 exercises). New ones were written.
- All photographs, the drawings of other projects, pictures made by image models and every animated picture of Gym visual.

## Machine text

`status` says it for each text: `source` is the text as the source publishes it, `project` was written for gym-week with AI help and
`machine` was written or translated by an AI model for this database. A source may have used machine translation itself, and
where it did, it does not say so. The machine texts passed automatic checks of structure, numbers and sides. No native speaker has reviewed them.
