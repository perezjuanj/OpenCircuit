import XCTest
@testable import OpenCircuit
import OpenCircuitKit

/// #397 polish (decision 101a/101c, #414 review N1): the sentences that start with a count are one
/// catalog plural each, so the verb, pronoun and case follow the count in Spanish and German. They used
/// to be a count fragment with the rest appended ("1 mañana fue" + " puntuadas cuando…"). Rendered here
/// through the app's own `de` and `es` bundles at 1, 2 and 5, whatever language the test host runs in.
final class CountSentenceTranslationTests: XCTestCase {
    private func bundle(_ lang: String) throws -> Bundle {
        let path = try XCTUnwrap(Bundle.main.path(forResource: lang, ofType: "lproj"), "no \(lang).lproj")
        return try XCTUnwrap(Bundle(path: path))
    }

    /// The `(count) -> sentence` under test, and the sentence for 1 and for 2 in German then Spanish.
    /// 5 reads like 2 in both languages, with the number in place of `{n}`.
    private struct Case {
        let name: String
        let render: (Int, Bundle) -> String
        let deOne, deMany, esOne, esMany: String
    }

    private let cases: [Case] = [
        Case(name: "headaches with no score", render: { PluralCopy.headachesFellOnUnscoredDays($0, bundle: $1) },
             deOne: "1 Kopfschmerzepisode fiel auf einen Tag, den OpenCircuit nicht bewertet hatte – aus der Zeit, bevor du dies eingeschaltet hast, aus Health importiert oder in einer Nacht, in der dein Wearable nicht getragen wurde oder nicht synchronisiert hatte.",
             deMany: "{n} Kopfschmerzepisoden fielen auf einen Tag, den OpenCircuit nicht bewertet hatte – aus der Zeit, bevor du dies eingeschaltet hast, aus Health importiert oder in einer Nacht, in der dein Wearable nicht getragen wurde oder nicht synchronisiert hatte.",
             esOne: "1 dolor de cabeza cayó en un día que OpenCircuit no había puntuado: de antes de que activaras esta función, importado de Salud o de una noche en que no usaste tu dispositivo o no se había sincronizado.",
             esMany: "{n} dolores de cabeza cayeron en un día que OpenCircuit no había puntuado: de antes de que activaras esta función, importados de Salud o de una noche en que no usaste tu dispositivo o no se había sincronizado."),
        Case(name: "mornings during a headache", render: { PluralCopy.morningsScoredDuringAHeadache($0, bundle: $1) },
             deOne: "1 Morgen wurde bewertet, als bereits Kopfschmerzen bestanden. Er kann in keine Richtung zählen – wir haben nichts vorhergesagt, was schon begonnen hatte.",
             deMany: "{n} Morgen wurden bewertet, als bereits Kopfschmerzen bestanden. Sie können in keine Richtung zählen – wir haben nichts vorhergesagt, was schon begonnen hatte.",
             esOne: "1 mañana se puntuó cuando ya había un dolor de cabeza en curso. No puede contar en ningún sentido: no predijimos algo que ya había empezado.",
             esMany: "{n} mañanas se puntuaron cuando ya había un dolor de cabeza en curso. No pueden contar en ningún sentido: no predijimos algo que ya había empezado."),
        Case(name: "mornings re-staged", render: { PluralCopy.morningsRestagedAfterScoring($0, bundle: $1) },
             deOne: "Bei 1 Morgen wurden die Schlafphasen nach dem Speichern des Werts neu berechnet, daher beschreibt der Wert nicht mehr die Nacht, die behalten wurde.",
             deMany: "Bei {n} Morgen wurden die Schlafphasen nach dem Speichern des Werts neu berechnet, daher beschreibt der Wert nicht mehr die Nacht, die behalten wurde.",
             esOne: "1 mañana tuvo sus fases de sueño recalculadas después de guardar la puntuación, así que la puntuación ya no describe la noche que se conservó.",
             esMany: "{n} mañanas tuvieron sus fases de sueño recalculadas después de guardar la puntuación, así que la puntuación ya no describe la noche que se conservó."),
        Case(name: "mornings too recent", render: { PluralCopy.scoredMorningsTooRecent($0, bundle: $1) },
             deOne: "1 bewerteter Morgen ist noch zu neu – der Tag danach ist noch nicht vorbei.",
             deMany: "{n} bewertete Morgen sind noch zu neu – der Tag danach ist noch nicht vorbei.",
             esOne: "1 mañana puntuada todavía es demasiado reciente: el día siguiente aún no ha terminado.",
             esMany: "{n} mañanas puntuadas todavía son demasiado recientes: el día siguiente aún no ha terminado."),
        Case(name: "scores from a newer version", render: { PluralCopy.scoresFromANewerVersion($0, bundle: $1) },
             deOne: "1 Wert wurde von einer neueren Version von OpenCircuit geschrieben und kann von dieser nicht gelesen werden.",
             deMany: "{n} Werte wurden von einer neueren Version von OpenCircuit geschrieben und können von dieser nicht gelesen werden.",
             esOne: "1 puntuación fue escrita por una versión más reciente de OpenCircuit y esta no puede leerla.",
             esMany: "{n} puntuaciones fueron escritas por una versión más reciente de OpenCircuit y esta no puede leerlas."),
        Case(name: "ring workout readings lost", render: { PluralCopy.recoveredReadingsLost($0, bundle: $1) },
             deOne: " Sein 1 Herzfrequenzwert ging mit der App verloren, daher kann nur die Zeit gespeichert werden.",
             deMany: " Seine {n} Herzfrequenzwerte gingen mit der App verloren, daher kann nur die Zeit gespeichert werden.",
             esOne: " Su 1 lectura de frecuencia cardiaca se perdió con la app, así que solo se puede guardar el tiempo.",
             esMany: " Sus {n} lecturas de frecuencia cardiaca se perdieron con la app, así que solo se puede guardar el tiempo."),
        Case(name: "ring workout readings lost, with calories", render: { PluralCopy.recoveredReadingsLostWithCalories($0, bundle: $1) },
             deOne: " Sein 1 Herzfrequenzwert ging mit der App verloren, daher können nur die Zeit und eine geschätzte Kaloriensumme gespeichert werden.",
             deMany: " Seine {n} Herzfrequenzwerte gingen mit der App verloren, daher können nur die Zeit und eine geschätzte Kaloriensumme gespeichert werden.",
             esOne: " Su 1 lectura de frecuencia cardiaca se perdió con la app, así que solo se pueden guardar el tiempo y un total estimado de calorías.",
             esMany: " Sus {n} lecturas de frecuencia cardiaca se perdieron con la app, así que solo se pueden guardar el tiempo y un total estimado de calorías."),
        Case(name: "workout deletion", render: { PluralCopy.healthReadingsRemoved($0, bundle: $1) },
             deOne: "Das Training wurde gelöscht, aber Health hat auch 1 Herzfrequenz- oder Schrittwert entfernt, der damit gesichert war, und er konnte nicht erneut gesichert werden. Er ist noch in OpenCircuit.",
             deMany: "Das Training wurde gelöscht, aber Health hat auch {n} Herzfrequenz- oder Schrittwerte entfernt, die damit gesichert waren, und sie konnten nicht erneut gesichert werden. Sie sind noch in OpenCircuit.",
             esOne: "El entrenamiento se eliminó, pero Salud también quitó 1 lectura de frecuencia cardiaca o pasos guardada con él y no se pudo volver a guardar. Sigue en OpenCircuit.",
             esMany: "El entrenamiento se eliminó, pero Salud también quitó {n} lecturas de frecuencia cardiaca o pasos guardadas con él y no se pudieron volver a guardar. Siguen en OpenCircuit."),
    ]

    func testEveryCountSentenceAgreesWithItsCountInGermanAndSpanish() throws {
        let (de, es) = (try bundle("de"), try bundle("es"))
        for c in cases {
            XCTAssertEqual(c.render(1, de), c.deOne, "de \(c.name) at 1")
            XCTAssertEqual(c.render(1, es), c.esOne, "es \(c.name) at 1")
            for n in [2, 5] {
                XCTAssertEqual(c.render(n, de), c.deMany.replacingOccurrences(of: "{n}", with: String(n)), "de \(c.name) at \(n)")
                XCTAssertEqual(c.render(n, es), c.esMany.replacingOccurrences(of: "{n}", with: String(n)), "es \(c.name) at \(n)")
            }
        }
    }
}
