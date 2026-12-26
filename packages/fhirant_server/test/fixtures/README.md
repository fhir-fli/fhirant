# Test fixtures

Published artefacts, copied here **verbatim**, so tests assert against what the
publisher shipped rather than against something I wrote to match my own code.

| file | source | why it is here |
|---|---|---|
| `StructureDefinition-us-core-patient.json` | `hl7.fhir.us.core#3.1.0`, HL7 US Core (CC0) | `$transform` resolves a profiled target through `StructureDefinition.type`. This profile's `type` is `Patient`, which is the case a last-path-segment reading gets wrong. It lived in `~/.fhir/packages` and the test **skipped on CI**, so the change it covers was unverified there. |
| `us-core-DiagnosticReport-chest-xray-report.json` | `hl7.fhir.us.core#9.0.0` `example/DiagnosticReport-chest-xray-report.json`, HL7 US Core (CC0) | A published XHTML file (`presentedForm`, `application/xhtml+xml`): a whole XHTML document with a DOCTYPE, head and body. The server must store it as published (Grey 2026-12-26, XHTML notes; `utils/safe_xhtml.dart`). |
| `scarab_demo_patient.json`, `scarab_demo_patients.json` | Scarab `assets/demo_patient.json` and `assets/demo_patients.json`, fhir-fli/scarab main a4f2c16 (2026-12-26), ours | The records a Scarab phone writes. A clinician on a phone must still sync every one of them up after the clinician list replaced `user/*.*` (auth/role_scopes.dart, Grey 2026-12-26). |

Do not trim these to "just the part the test needs". A trimmed fixture is my
construction, and then the test only proves the code agrees with me.
