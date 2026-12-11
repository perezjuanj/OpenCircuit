# Translation glossary (Spanish, German, Brazilian Portuguese, Italian, French)

The fixed terms for #397 step 2 (decision 100c) and the pt-BR/it/fr round (decision 112b). Every Spanish (`es`),
German (`de`), Brazilian Portuguese (`pt-BR`), Italian (`it`) and French (`fr`) value in the string catalogs
follows these tables; `LocalizationGlossaryTests` reads it and fails when a value whose
English uses a checked term does not contain the translation's **match** text.

The current translations are machine-generated and await a native speaker's review. Change a term here
first, then in every value that uses it, in one commit; the test keeps the two in step.

## Register and region

- **Spanish:** neutral Latin American Spanish. `tú`, never `usted` or `vosotros`, and no Spain-only
  vocabulary (`celular`/`iPhone`, not `móvil`; `computadora`, not `ordenador`). Apple's Latin American
  spelling `frecuencia cardiaca` (no accent).
- **German:** `du` throughout (`du`, `dein`, `dich`), never `Sie`. Imperatives in the `du` form
  ("Tippe", "Öffne", "Verbinde").
- **Brazilian Portuguese (`pt-BR`):** `você` throughout (`você`, `seu`, `sua`), never `tu`/`teu` or
  `o senhor`. Brazilian spelling and vocabulary (`celular`/`iPhone`, `tela`, `arquivo`, `treino`).
  Imperatives in the `você` form ("Toque", "Abra", "Conecte").
- **Italian (`it`):** `tu` throughout (`tu`, `tuo`, `tua`, `ti`), never `Lei` or `voi`. Imperatives in the
  `tu` form ("Tocca", "Apri", "Collega").
- **French (`fr`):** `vous` throughout (`vous`, `votre`, `vos`), as Apple's own French apps address the user;
  never `tu`/`ton`/`ta`. Imperatives in the `vous` form ("Touchez", "Ouvrez", "Connectez"). A narrow
  no-break space (U+202F) or a plain space before `:` `;` `?` `!` is fine; never a straight apostrophe
  where a typographic one (’) reads (also in Italian and Portuguese).
- **Apple names follow Apple's own es/de names:** Apple Health is "Salud" / "Health", Shortcuts is
  "Atajos" / "Kurzbefehle", Siri is "Siri", Live Activity is "Actividad en vivo" / "Live-Aktivität",
  the Sleep Focus is the "Dormir" / "Schlafen" focus, Settings is "Configuración" / "Einstellungen".
- **Apple names in pt-BR/it/fr follow Apple's own names:** Apple Health is "Saúde" / "Salute" / "Santé",
  Shortcuts is "Atalhos" / "Comandi Rapidi" / "Raccourcis", Siri is "Siri", Live Activity is "Atividade ao
  Vivo" / "Attività in tempo reale" / "Activité en direct", Settings is "Ajustes" / "Impostazioni" /
  "Réglages", the Sleep Focus is the "Sono" / "Riposo notturno" / "Sommeil" focus ("Foco" / "Full immersion" /
  "Concentration").
- **Never translated:** OpenCircuit, RingConn, Amazfit Helio Strap, Helio, Zepp, Apple Watch, iPhone,
  Bluetooth, PAI, REM, ODI, SpO₂, bpm, ms, and every bibliographic citation (author, title, journal).
- **Meaning, not polish (100d):** a translation never makes a health claim stronger or weaker, never adds
  a number, and keeps every hedge ("may" → "puede" / "kann" / "pode" / "può" / "peut", "about" → "aprox." / "etwa" /
  "cerca de" / "circa" / "environ", "estimate" → "estimación" / "Schätzung" / "estimativa" / "stima" /
  "estimation"). The medical disclaimers are translated in full.
- **Formats (100e):** every value keeps its source's format specifiers. When the word order needs a
  reorder, use positional specifiers (`%1$@`, `%2$lld`) in the source's index order.

## Terms

Match is checked case-insensitively as a substring, so it is written as the stem that every inflection
keeps (e.g. `recuperaci` covers "recuperación"; `kopfschmerz` covers "Kopfschmerzen"). The English
column is matched as a whole word, case-sensitively unless the row says "any case". A row marked
`no` in **Checked** is the fixed term but is not tested (its English is too generic to match safely).
A match cell may list alternatives separated by ` / ` (a plural that changes the stem, Portuguese
"anel" / "anéis"); any one of them satisfies it.

| English | Spanish (es) | German (de) | es match | de match | Checked | Notes |
|---|---|---|---|---|---|---|
| Recovery | Recuperación | Erholung | recuperaci | erholung | yes | The score and its screen |
| Strain | Esfuerzo | Belastung | esfuerzo | belastung | yes | The score and its screen |
| Sleep score | Puntuación de sueño | Schlafwert | puntuación de sueño | schlafwert | yes | |
| Sleep need | Necesidad de sueño | Schlafbedarf | necesidad de sueño | schlafbedarf | yes | |
| HRV | VFC | HRV | VFC | HRV | yes | Heart-rate variability (es: variabilidad de la frecuencia cardiaca) |
| Recovery HRV | VFC de recuperación | Erholungs-HRV | vfc de recuperaci | erholungs-hrv | yes | Health's RMSSD HRV type |
| resting heart rate | frecuencia cardiaca en reposo | Ruheherzfrequenz | frecuencia cardiaca en reposo | ruheherzfrequenz | yes | any case |
| heart rate | frecuencia cardiaca | Herzfrequenz | frecuencia cardiaca | herzfrequenz | yes | any case; also "heart-rate" |
| Heart rate recovery | Recuperación de la frecuencia cardiaca | Herzfrequenzerholung | recuperaci | erholung | no | Workout detail |
| SpO₂ | SpO₂ | SpO₂ | SpO₂ | SpO₂ | yes | Unchanged |
| blood oxygen | oxígeno en la sangre | Blutsauerstoff | oxígeno en la sangre | blutsauerstoff | yes | any case; Apple Health's name |
| respiratory rate | frecuencia respiratoria | Atemfrequenz | frecuencia respiratoria | atemfrequenz | yes | any case |
| skin temperature | temperatura de la piel | Hauttemperatur | temperatura de la piel | hauttemperatur | yes | any case |
| Vitals | Signos vitales | Vitalwerte | signos vitales | vitalwerte | yes | The card and its screen |
| Today | Hoy | Heute | hoy | heute | yes | The tab |
| Activity | Actividad | Aktivität | actividad | aktivität | yes | The tab; also inside "Live Activity" |
| Trends | Tendencias | Trends | tendencia | trend | yes | The tab |
| Profile | Perfil | Profil | perfil | profil | yes | The tab |
| Sleep | Sueño | Schlaf | | | no | The tab; too generic to test |
| Sources & methods | Fuentes y métodos | Quellen und Methoden | fuentes y métodos | quellen und methoden | yes | also "Sources and methods" |
| Training load | Carga de entrenamiento | Trainingslast | carga de entrenamiento | trainingslast | yes | |
| VO₂ max | VO₂ máx. | VO₂max | VO₂ máx | VO₂max | yes | |
| Stress | Estrés | Stress | estrés | stress | yes | |
| workout | entrenamiento | Training | entrenamiento | training | yes | any case; plural "workouts" |
| nap | siesta | Nickerchen | siesta | nickerchen | yes | any case; plural "naps" |
| ring | anillo | Ring | anillo | ring | yes | The device (lowercase English only) |
| strap | banda | Armband | banda | armband | yes | The device (lowercase English only) |
| wearable | dispositivo | Wearable | dispositivo | wearable | yes | any case |
| sync | sincronizar / sincronización | synchronisieren / Synchronisierung | sincroniz | synchronis | yes | any case; also "syncs", "syncing", "synced" |
| estimate | estimación / estimar | Schätzung / schätzen | estim | schätz | yes | any case; also "estimated", "estimates" |
| baseline | valor de referencia | Basiswert | referencia | basiswert | yes | any case |
| headache | dolor de cabeza | Kopfschmerzen | dolor | kopfschmerz | yes | any case |
| Apple Health | Salud | Health | salud | health | yes | Apple's own names |
| Shortcuts | Atajos | Kurzbefehle | atajo | kurzbefehl | yes | The app |
| Live Activity | Actividad en vivo | Live-Aktivität | actividad en vivo | live-aktivität | yes | |
| Sleep Focus | modo de concentración Dormir | Fokus „Schlafen“ | dormir | schlafen | yes | |
| bedtime | hora de dormir | Schlafenszeit | hora de dormir | schlafenszeit | yes | any case |
| wake alarm | alarma para despertar | Weckalarm | alarma | weckalarm | yes | any case |
| steps | pasos | Schritte | paso | schritt | yes | any case; the count, not "next steps" |
| active energy | energía activa | aktive Energie | energía activa | energie | yes | any case; Apple Health's name |
| resting energy | energía en reposo | Ruheenergie | energía en reposo | ruheenergie | yes | any case; Apple Health's name |
| calories | calorías | Kalorien | caloría | kalorien | yes | any case |
| Device Info | Información del dispositivo | Geräteinfo | información del dispositivo | geräteinfo | yes | The screen |
| Diagnostics | Diagnóstico | Diagnose | diagnóstico | diagnose | no | |
| cycle | ciclo | Zyklus | ciclo | zyklus | no | Menstrual cycle; English also means "cycling" |
| Light | Ligero | Leicht | | | no | Sleep stage (exact value) |
| Deep | Profundo | Tief | | | no | Sleep stage (exact value) |
| REM | REM | REM | | | no | Sleep stage (exact value) |
| Awake | Despierto | Wach | | | no | Sleep stage (exact value) |

## Terms: Brazilian Portuguese, Italian, French (decision 112b)

Every row of the table above has a row here, with the same English and the same **Checked** and
**any case** rules (taken from the row above). Apple Health's own pt-BR/it/fr names are used where one exists.

| English | Portuguese (pt-BR) | Italian (it) | French (fr) | pt-BR match | it match | fr match | Notes |
|---|---|---|---|---|---|---|---|
| Recovery | Recuperação | Recupero | Récupération | recupera | recuper | récupér | |
| Strain | Esforço | Sforzo | Effort | esforço | sforz | effort | |
| Sleep score | Pontuação do sono | Punteggio del sonno | Score de sommeil | pontuação do sono | punteggio del sonno | score de sommeil | |
| Sleep need | Necessidade de sono | Fabbisogno di sonno | Besoin de sommeil | necessidade de sono | fabbisogno di sonno | besoin de sommeil | |
| HRV | VFC | HRV | VFC | VFC | HRV | VFC | pt-BR/fr: Apple's abbreviation (variabilidade da frequência cardíaca / variabilité de la fréquence cardiaque) |
| Recovery HRV | VFC de recuperação | HRV di recupero | VFC de récupération | vfc de recupera | hrv di recuper | vfc de récupér | |
| resting heart rate | frequência cardíaca em repouso | frequenza cardiaca a riposo | fréquence cardiaque au repos | frequência cardíaca em repouso | frequenza cardiaca a riposo | fréquence cardiaque au repos | |
| heart rate | frequência cardíaca | frequenza cardiaca | fréquence cardiaque | frequência cardíaca | frequenza cardiaca | fréquence cardiaque | |
| Heart rate recovery | Recuperação da frequência cardíaca | Recupero della frequenza cardiaca | Récupération de la fréquence cardiaque | recupera | recuper | récupér | |
| SpO₂ | SpO₂ | SpO₂ | SpO₂ | SpO₂ | SpO₂ | SpO₂ | Unchanged |
| blood oxygen | oxigênio no sangue | ossigeno nel sangue | oxygène sanguin | oxigênio no sangue | ossigeno nel sangue | oxygène sanguin | Apple Health's names |
| respiratory rate | frequência respiratória | frequenza respiratoria | fréquence respiratoire | frequência respiratória | frequenza respiratoria | fréquence respiratoire | |
| skin temperature | temperatura da pele | temperatura cutanea | température cutanée | temperatura da pele | temperatura cutanea | température cutanée | |
| Vitals | Sinais vitais | Parametri vitali | Signes vitaux | sinais vitais | parametri vitali | signes vitaux | Apple's Vitals app |
| Today | Hoje | Oggi | Aujourd’hui | hoje | oggi | aujourd | |
| Activity | Atividade | Attività | Activité | atividade | attività | activité | |
| Trends | Tendências | Tendenze | Tendances | tendência | tendenz | tendance | |
| Profile | Perfil | Profilo | Profil | perfil | profil | profil | |
| Sleep | Sono | Sonno | Sommeil | | | | |
| Sources & methods | Fontes e métodos | Fonti e metodi | Sources et méthodes | fontes e métodos | fonti e metodi | sources et méthodes | |
| Training load | Carga de treino | Carico di allenamento | Charge d’entraînement | carga de treino | carico di allenamento | charge d’entraînement | |
| VO₂ max | VO₂ máx. | VO₂ max | VO₂ max | VO₂ máx | VO₂ max | VO₂ max | |
| Stress | Estresse | Stress | Stress | estresse | stress | stress | |
| workout | treino | allenamento | entraînement | treino | allenament | entraînement | |
| nap | soneca | pisolino | sieste | soneca | pisolin | sieste | |
| ring | anel | anello | bague | anel / anéis | anell | bague | The device |
| strap | pulseira | fascia | bracelet | pulseira | fasci | bracelet | The device |
| wearable | dispositivo | dispositivo | appareil | dispositivo | dispositiv | appareil | |
| sync | sincronizar / sincronização | sincronizzare / sincronizzazione | synchroniser / synchronisation | sincroniz | sincronizz | synchro | |
| estimate | estimativa / estimar | stima / stimare | estimation / estimer | estim | stim | estim | |
| baseline | valor de referência | valore di riferimento | valeur de référence | referência | riferiment | référence | |
| headache | dor de cabeça | mal di testa | mal de tête | cabeça | mal di testa | de tête | plural "dores de cabeça" / "maux de tête" |
| Apple Health | Saúde | Salute | Santé | saúde | salute | santé | Apple's own names |
| Shortcuts | Atalhos | Comandi Rapidi | Raccourcis | atalho | comandi rapidi | raccourci | The app |
| Live Activity | Atividade ao Vivo | Attività in tempo reale | Activité en direct | atividade ao vivo | attività in tempo reale | activité en direct | |
| Sleep Focus | foco Sono | full immersion Riposo notturno | concentration Sommeil | sono | riposo | sommeil | |
| bedtime | hora de dormir | ora di andare a letto | heure du coucher | hora de dormir | letto | coucher | |
| wake alarm | alarme para despertar | sveglia | alarme de réveil | alarme | sveglia | réveil | |
| steps | passos | passi | pas | passo | pass | pas | The count |
| active energy | energia ativa | energia attiva | énergie active | energia ativa | energia attiva | énergie active | Apple Health's name |
| resting energy | energia em repouso | energia a riposo | énergie au repos | energia em repouso | energia a riposo | énergie au repos | Apple Health's name |
| calories | calorias | calorie | calories | caloria | calori | calori | |
| Device Info | Informações do dispositivo | Informazioni dispositivo | Infos sur l’appareil | informações do dispositivo | informazioni dispositivo | sur l’appareil | The screen |
| Diagnostics | Diagnóstico | Diagnostica | Diagnostics | diagnóstico | diagnostica | diagnostic | |
| cycle | ciclo | ciclo | cycle | ciclo | ciclo | cycle | Menstrual cycle |
| Light | Leve | Leggero | Léger | | | | Sleep stage (exact value) |
| Deep | Profundo | Profondo | Profond | | | | Sleep stage (exact value) |
| REM | REM | REM | REM | | | | Sleep stage; never translated (above) |
| Awake | Acordado | Sveglio | Éveillé | | | | Sleep stage (exact value) |
