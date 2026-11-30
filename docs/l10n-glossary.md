# Translation glossary (Spanish, German)

The fixed terms for #397 step 2 (decision 100c). Every Spanish (`es`) and German (`de`) value in the
string catalogs follows this table; `LocalizationGlossaryTests` reads it and fails when a value whose
English uses a checked term does not contain the translation's **match** text.

The current translations are machine-generated and await a native speaker's review. Change a term here
first, then in every value that uses it, in one commit; the test keeps the two in step.

## Register and region

- **Spanish:** neutral Latin American Spanish. `tú`, never `usted` or `vosotros`, and no Spain-only
  vocabulary (`celular`/`iPhone`, not `móvil`; `computadora`, not `ordenador`). Apple's Latin American
  spelling `frecuencia cardiaca` (no accent).
- **German:** `du` throughout (`du`, `dein`, `dich`), never `Sie`. Imperatives in the `du` form
  ("Tippe", "Öffne", "Verbinde").
- **Apple names follow Apple's own es/de names:** Apple Health is "Salud" / "Health", Shortcuts is
  "Atajos" / "Kurzbefehle", Siri is "Siri", Live Activity is "Actividad en vivo" / "Live-Aktivität",
  the Sleep Focus is the "Dormir" / "Schlafen" focus, Settings is "Configuración" / "Einstellungen".
- **Never translated:** OpenCircuit, RingConn, Amazfit Helio Strap, Helio, Zepp, Apple Watch, iPhone,
  Bluetooth, PAI, REM, ODI, SpO₂, bpm, ms, and every bibliographic citation (author, title, journal).
- **Meaning, not polish (100d):** a translation never makes a health claim stronger or weaker, never adds
  a number, and keeps every hedge ("may" → "puede" / "kann", "about" → "aprox." / "etwa",
  "estimate" → "estimación" / "Schätzung"). The medical disclaimers are translated in full.
- **Formats (100e):** every value keeps its source's format specifiers. When the word order needs a
  reorder, use positional specifiers (`%1$@`, `%2$lld`) in the source's index order.

## Terms

Match is checked case-insensitively as a substring, so it is written as the stem that every inflection
keeps (e.g. `recuperaci` covers "recuperación"; `kopfschmerz` covers "Kopfschmerzen"). The English
column is matched as a whole word, case-sensitively unless the row says "any case". A row marked
`no` in **Checked** is the fixed term but is not tested (its English is too generic to match safely).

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
