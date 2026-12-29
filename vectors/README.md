# The session corpus

Recorded sessions, certificate material and signed meter readings. Every port in this repository —
Swift, Kotlin, TypeScript, the WebView app and the Capacitor plugin — is held to these files, and
so is the C# side in the conformance repository above.

**Generated. Do not hand-edit.** They are written by `ISO15118ConformanceTests.Simulation`, whose
regenerators are `[Explicit]` precisely because these bytes are an oracle for four other languages:
they must change when somebody means them to and never as a side effect of a test run.

| File(s) | Written by |
|---|---|
| `Session.*.trace.json`, `Session.ocpp-transactions.json` | `SessionTraceCorpusTests.RegenerateTheCorpus` |
| `Session.pnc-material.json` | `SessionTraceCorpusTests.RegenerateThePncMaterial` |
| `Session.oem-material.json` | `SessionTraceCorpusTests.RegenerateTheOemMaterial` |
| `Session.resume-material.json` | `SessionTraceCorpusTests.RegenerateTheResumeMaterial` |
| `Certificate.chain.vectors.json` | `CertificateChainCorpusTests` |
| `Meter.signing.vectors.json` | `MeterVectorTests` |
| `Tariff.signature.vectors.json` | `TariffSignatureCorpusTests.RegenerateTheCorpus` |
| `PriceSchedule.signature.vectors.json` | `PriceScheduleSignatureCorpusTests.RegenerateTheCorpus` |
| `Contract.provisioning.vectors.json` | `ContractProvisioningCorpusTests.RegenerateTheCorpus` |

**What a station signs, and what it signed before.** Both standards want the `SignedInfo` encoded with
the schema of XMLDSig alone ([V2G2-1020], [V2G20-1449]). Our own station does that since 2026-12-28, and
the cases and recordings have that form unless they say otherwise. Before that it used the grammar of the
message set. A car accepts both, so the older form keeps cases of its own: `older-grammar-*`,
`install-older-grammar*` and `signed-msgdef`.

**What the keys in `Contract.provisioning.vectors.json` are wrapped with** changed the same day. Until
then the file pinned two key derivations that nobody else has, and three languages agreed on them. Now they
are those of [V2G2-818] and [V2G20-2535], and a -20 key is bound to the car's PCID and to the contract
certificate ([V2G20-2492]).

## Two kinds of file, and they are not interchangeable

`Session.*.trace.json` is a **recording**: what actually crossed the wire, replayed byte for byte.
`*.vectors.json` is a **corpus of named cases**: bytes paired with the conclusion an implementation
must reach about them.

The split is not stylistic. A recording can only hold what a message carries, and three of the
things a port must get right never appear in one:

- **A verdict.** Whether a tariff, a price schedule or a provisioning response verified is something
  the car decides and never tells the station. A replayed signed message proves a port can parse it;
  only a corpus proves the port judges it.
- **A negative.** No station sends a tampered digest or signs with the wrong key, so the cases where
  a broken verifier still answers "fine" cannot be recorded — they have to be constructed.
- **A key that was never transmitted.** `Contract.provisioning.vectors.json` carries
  `recoveredKeyD`: the private scalar a car must derive from an ECDH, a KDF and a cipher. Nothing
  echoes it, so two implementations can disagree about it forever without any message looking wrong.

Conversely a *sequence* — which messages, in which order, how many times — is on the wire and
nowhere else, so it wants a recording rather than a corpus.

## Why they live here and not with the generator

They used to live with it, in `ISO15118ConformanceTests.Simulation/Vectors/`, and the ports read
them across the repository boundary as `../../ISO15118ConformanceTests.Simulation/Vectors/…`. That
is a submodule reading its own superproject: the conformance repository carries this one as
`libs/EVSimulatorApp`, so the dependency pointed back up at its parent. A checkout of this
repository on its own could not pass its own test suite — fifty-odd failures, all of them
`session trace not found at …` — and CI had to check out the parent first and then this commit
underneath it, purely to put a directory of JSON above the tree under test.

Git submodules are one-way: a parent pins a child, and a child knows nothing of its parent. So the
corpus moved down here, where the things held to it live, and the generator writes into
`libs/EVSimulatorApp/vectors/`. Regenerating now produces a commit here and a submodule bump above —
which is the normal shape of generated data crossing that boundary, and readable in the history.

## Adding a recording is not one edit

The corpus is small enough to look simple and coupled enough not to be. Recording a scenario means:

1. Add it to the `Scenarios` table in `SessionTraceCorpusTests`, then run `RegenerateTheCorpus`.
2. **Restore what churned but did not change.** ECDSA picks a fresh nonce per run, so every signed
   trace differs in its signature bytes and nothing else. Restore those — but restore *all* of a
   session's files or none: `Session.ocpp-transactions.json` was once regenerated while the traces
   beside it were restored, and the two corpora then disagreed about the same session, with the
   station's signed reading no longer the one the car saw.
3. **Regenerate `bridge/EVSimulatorApp.Bridge.Tests/Vectors/Bridge.events.json`.** It is derived
   from this directory and its test walks *every* trace here, so a new recording turns it red at
   once.
4. **Name the scenario in each port that has a state machine** — Swift and Kotlin both, and they
   are separate lists. A recording no test names is invisible; that has happened here twice.

Two of those steps have a subtlety worth knowing before you meet it.

**Restoring is per *frame*, not per field.** A signature is inside the frame as well as in its own
JSON field, so putting the old `signature` back while keeping the new `frame` leaves a file that
contradicts itself. Take the whole `request` or `response` object from the checked-in recording.
`Session.ocpp-transactions.json` is the exception: its outer JSON is assembled by hand rather than by
a serialiser, so edit its `signedMeterData` values as text and leave the new sessions' entries alone.

**Not every response can be reproduced.** A contract-provisioning response mints a certificate, a key
pair and an ephemeral ECDH pair every time it is sent — a station that answered twice with the same
bytes would be handing two cars the same private key. Those responses are listed in the scenario's
`FreshlyIssuedResponses` and skipped by the re-recording comparison; everything else, requests
included, is still compared exactly.
