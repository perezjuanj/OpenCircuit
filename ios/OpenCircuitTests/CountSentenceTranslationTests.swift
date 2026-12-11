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

    /// Decision 112e: the same sentences in Brazilian Portuguese, Italian and French, at 1, 2 and 5.
    private struct NewCase {
        let name, lang: String
        let render: (Int, Bundle) -> String
        let one, many: String
    }

    private let newLanguageCases: [NewCase] = [
        NewCase(name: "headaches with no score", lang: "pt-BR", render: { PluralCopy.headachesFellOnUnscoredDays($0, bundle: $1) },
                one: "1 dor de cabeça caiu em um dia que o OpenCircuit não tinha pontuado — de antes de você ativar este recurso, importada do app Saúde ou de uma noite em que seu dispositivo não foi usado ou não tinha sincronizado.",
                many: "{n} dores de cabeça caíram em um dia que o OpenCircuit não tinha pontuado — de antes de você ativar este recurso, importadas do app Saúde ou de uma noite em que seu dispositivo não foi usado ou não tinha sincronizado."),
        NewCase(name: "headaches with no score", lang: "it", render: { PluralCopy.headachesFellOnUnscoredDays($0, bundle: $1) },
                one: "1 mal di testa è capitato in un giorno a cui OpenCircuit non aveva dato un punteggio — da prima che attivassi questa funzione, importato dall’app Salute, o in una notte in cui il tuo dispositivo non era indossato o non si era sincronizzato.",
                many: "{n} mal di testa sono capitati in un giorno a cui OpenCircuit non aveva dato un punteggio — da prima che attivassi questa funzione, importati dall’app Salute, o in una notte in cui il tuo dispositivo non era indossato o non si era sincronizzato."),
        NewCase(name: "headaches with no score", lang: "fr", render: { PluralCopy.headachesFellOnUnscoredDays($0, bundle: $1) },
                one: "1 mal de tête est tombé un jour qu’OpenCircuit n’avait pas évalué — d’avant l’activation de cette fonction, importé depuis l’app Santé, ou une nuit où votre appareil n’était pas porté ou ne s’était pas synchronisé.",
                many: "{n} maux de tête sont tombés un jour qu’OpenCircuit n’avait pas évalué — d’avant l’activation de cette fonction, importés depuis l’app Santé, ou une nuit où votre appareil n’était pas porté ou ne s’était pas synchronisé."),
        NewCase(name: "mornings during a headache", lang: "pt-BR", render: { PluralCopy.morningsScoredDuringAHeadache($0, bundle: $1) },
                one: "1 manhã foi pontuada quando uma dor de cabeça já estava em curso. Essas não contam nem a favor nem contra — não previmos algo que já tinha começado.",
                many: "{n} manhãs foram pontuadas quando uma dor de cabeça já estava em curso. Essas não contam nem a favor nem contra — não previmos algo que já tinha começado."),
        NewCase(name: "mornings during a headache", lang: "it", render: { PluralCopy.morningsScoredDuringAHeadache($0, bundle: $1) },
                one: "1 mattina è stata valutata mentre un mal di testa era già in corso. Queste non possono contare in nessun senso — non abbiamo previsto qualcosa che era già iniziato.",
                many: "{n} mattine sono state valutate mentre un mal di testa era già in corso. Queste non possono contare in nessun senso — non abbiamo previsto qualcosa che era già iniziato."),
        NewCase(name: "mornings during a headache", lang: "fr", render: { PluralCopy.morningsScoredDuringAHeadache($0, bundle: $1) },
                one: "1 matin a été évalué alors qu’un mal de tête était déjà en cours. Ces matins ne peuvent compter ni dans un sens ni dans l’autre — nous n’avons pas prédit quelque chose qui avait déjà commencé.",
                many: "{n} matins ont été évalués alors qu’un mal de tête était déjà en cours. Ces matins ne peuvent compter ni dans un sens ni dans l’autre — nous n’avons pas prédit quelque chose qui avait déjà commencé."),
        NewCase(name: "mornings re-staged", lang: "pt-BR", render: { PluralCopy.morningsRestagedAfterScoring($0, bundle: $1) },
                one: "1 manhã teve as fases do sono recalculadas depois que a pontuação foi salva, então a pontuação já não descreve a noite que foi mantida.",
                many: "{n} manhãs tiveram as fases do sono recalculadas depois que a pontuação foi salva, então a pontuação já não descreve a noite que foi mantida."),
        NewCase(name: "mornings re-staged", lang: "it", render: { PluralCopy.morningsRestagedAfterScoring($0, bundle: $1) },
                one: "1 mattina ha avuto le fasi del sonno ricalcolate dopo il salvataggio del punteggio, quindi il punteggio non descrive più la notte conservata.",
                many: "{n} mattine hanno avuto le fasi del sonno ricalcolate dopo il salvataggio del punteggio, quindi il punteggio non descrive più la notte conservata."),
        NewCase(name: "mornings re-staged", lang: "fr", render: { PluralCopy.morningsRestagedAfterScoring($0, bundle: $1) },
                one: "1 matin a vu ses phases de sommeil recalculées après l’enregistrement du score : le score ne décrit donc plus la nuit conservée.",
                many: "{n} matins ont vu leurs phases de sommeil recalculées après l’enregistrement du score : le score ne décrit donc plus la nuit conservée."),
        NewCase(name: "mornings too recent", lang: "pt-BR", render: { PluralCopy.scoredMorningsTooRecent($0, bundle: $1) },
                one: "1 manhã pontuada ainda é recente demais — o dia seguinte ainda não terminou.",
                many: "{n} manhãs pontuadas ainda são recentes demais — o dia seguinte ainda não terminou."),
        NewCase(name: "mornings too recent", lang: "it", render: { PluralCopy.scoredMorningsTooRecent($0, bundle: $1) },
                one: "1 mattina valutata è ancora troppo recente — il giorno successivo non è ancora finito.",
                many: "{n} mattine valutate sono ancora troppo recenti — il giorno successivo non è ancora finito."),
        NewCase(name: "mornings too recent", lang: "fr", render: { PluralCopy.scoredMorningsTooRecent($0, bundle: $1) },
                one: "1 matin évalué est encore trop récent — le jour suivant n’est pas encore terminé.",
                many: "{n} matins évalués sont encore trop récents — le jour suivant n’est pas encore terminé."),
        NewCase(name: "scores from a newer version", lang: "pt-BR", render: { PluralCopy.scoresFromANewerVersion($0, bundle: $1) },
                one: "1 pontuação foi gravada por uma versão mais recente do OpenCircuit e não pode ser lida por esta.",
                many: "{n} pontuações foram gravadas por uma versão mais recente do OpenCircuit e não podem ser lidas por esta."),
        NewCase(name: "scores from a newer version", lang: "it", render: { PluralCopy.scoresFromANewerVersion($0, bundle: $1) },
                one: "1 punteggio è stato scritto da una versione più recente di OpenCircuit e non può essere letto da questa.",
                many: "{n} punteggi sono stati scritti da una versione più recente di OpenCircuit e non possono essere letti da questa."),
        NewCase(name: "scores from a newer version", lang: "fr", render: { PluralCopy.scoresFromANewerVersion($0, bundle: $1) },
                one: "1 score a été écrit par une version plus récente d’OpenCircuit et ne peut pas être lu par celle-ci.",
                many: "{n} scores ont été écrits par une version plus récente d’OpenCircuit et ne peuvent pas être lus par celle-ci."),
        NewCase(name: "ring workout readings lost", lang: "pt-BR", render: { PluralCopy.recoveredReadingsLost($0, bundle: $1) },
                one: " Sua 1 leitura de frequência cardíaca foi perdida com o app, então só é possível salvar o horário.",
                many: " Suas {n} leituras de frequência cardíaca foram perdidas com o app, então só é possível salvar o horário."),
        NewCase(name: "ring workout readings lost", lang: "it", render: { PluralCopy.recoveredReadingsLost($0, bundle: $1) },
                one: " La sua 1 lettura della frequenza cardiaca è andata persa con l’app, quindi si può salvare solo l’orario.",
                many: " Le sue {n} letture della frequenza cardiaca sono andate perse con l’app, quindi si può salvare solo l’orario."),
        NewCase(name: "ring workout readings lost", lang: "fr", render: { PluralCopy.recoveredReadingsLost($0, bundle: $1) },
                one: " Sa 1 mesure de fréquence cardiaque a été perdue avec l’app : seul l’horaire peut être enregistré.",
                many: " Ses {n} mesures de fréquence cardiaque ont été perdues avec l’app : seul l’horaire peut être enregistré."),
        NewCase(name: "ring workout readings lost, with calories", lang: "pt-BR", render: { PluralCopy.recoveredReadingsLostWithCalories($0, bundle: $1) },
                one: " Sua 1 leitura de frequência cardíaca foi perdida com o app, então só é possível salvar o horário e um total estimado de calorias.",
                many: " Suas {n} leituras de frequência cardíaca foram perdidas com o app, então só é possível salvar o horário e um total estimado de calorias."),
        NewCase(name: "ring workout readings lost, with calories", lang: "it", render: { PluralCopy.recoveredReadingsLostWithCalories($0, bundle: $1) },
                one: " La sua 1 lettura della frequenza cardiaca è andata persa con l’app, quindi si possono salvare solo l’orario e un totale stimato delle calorie.",
                many: " Le sue {n} letture della frequenza cardiaca sono andate perse con l’app, quindi si possono salvare solo l’orario e un totale stimato delle calorie."),
        NewCase(name: "ring workout readings lost, with calories", lang: "fr", render: { PluralCopy.recoveredReadingsLostWithCalories($0, bundle: $1) },
                one: " Sa 1 mesure de fréquence cardiaque a été perdue avec l’app : seuls l’horaire et un total estimé de calories peuvent être enregistrés.",
                many: " Ses {n} mesures de fréquence cardiaque ont été perdues avec l’app : seuls l’horaire et un total estimé de calories peuvent être enregistrés."),
        NewCase(name: "workout deletion", lang: "pt-BR", render: { PluralCopy.healthReadingsRemoved($0, bundle: $1) },
                one: "O treino foi apagado, mas o app Saúde também removeu 1 leitura de frequência cardíaca ou de passos salva com ele, e não foi possível salvá-la de volta. Ela ainda está no OpenCircuit.",
                many: "O treino foi apagado, mas o app Saúde também removeu {n} leituras de frequência cardíaca ou de passos salvas com ele, e não foi possível salvá-las de volta. Elas ainda estão no OpenCircuit."),
        NewCase(name: "workout deletion", lang: "it", render: { PluralCopy.healthReadingsRemoved($0, bundle: $1) },
                one: "L’allenamento è stato eliminato, ma Salute ha rimosso anche 1 lettura di frequenza cardiaca o passi salvata con esso, e non è stato possibile salvarla di nuovo. È ancora in OpenCircuit.",
                many: "L’allenamento è stato eliminato, ma Salute ha rimosso anche {n} letture di frequenza cardiaca o passi salvate con esso, e non è stato possibile salvarle di nuovo. Sono ancora in OpenCircuit."),
        NewCase(name: "workout deletion", lang: "fr", render: { PluralCopy.healthReadingsRemoved($0, bundle: $1) },
                one: "L’entraînement a été supprimé, mais l’app Santé a aussi retiré 1 mesure de fréquence cardiaque ou de pas enregistrée avec lui, et elle n’a pas pu être réenregistrée. Elle est toujours dans OpenCircuit.",
                many: "L’entraînement a été supprimé, mais l’app Santé a aussi retiré {n} mesures de fréquence cardiaque ou de pas enregistrées avec lui, et elles n’ont pas pu être réenregistrées. Elles sont toujours dans OpenCircuit."),
    ]

    func testEveryCountSentenceAgreesWithItsCountInPortugueseItalianAndFrench() throws {
        for c in newLanguageCases {
            let b = try bundle(c.lang)
            XCTAssertEqual(c.render(1, b), c.one, "\(c.lang) \(c.name) at 1")
            for n in [2, 5] {
                XCTAssertEqual(c.render(n, b), c.many.replacingOccurrences(of: "{n}", with: String(n)), "\(c.lang) \(c.name) at \(n)")
            }
        }
    }
}
