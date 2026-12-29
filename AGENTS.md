# EVSimulatorApp

An app that simulates an electric car speaking ISO 15118-2 and -20 against a real charging station, with ports
of the codec and the car to Kotlin, Swift and TypeScript.

## Orientation

- `README.md` — what is in which directory. `docs/CONCEPT.md` — the design. `docs/roadmap.md`,
  `docs/mobile-workplan.md` — status and plans.
- `vectors/README.md` — the session corpus: who writes it and what a new recording involves. Read it before you
  touch anything in `vectors/`.
- **The ISO 15118 stack is not here.** It is the submodule `libs/WWCP_ISO15118`, with an `AGENTS.md` of its own.
- **The interoperability tests are not here either.** They are in `ISO15118ConformanceTests`, which carries this
  repository as a submodule.

## Build & test

```bash
git submodule update --init --recursive
```

**The ports** need no ISO schemas, since their codecs and vectors are checked in. One script runs them, here and
in the CI:

```bash
bash tools/port-gates.sh
```

Single gates: `bash tools/port-gates.sh kotlin typescript`. Kotlin needs a JDK, the others need Node. Swift needs
macOS in practice and is reported as skipped elsewhere.

**The C# side** needs the schemas. `libs/WWCP_ISO15118/tools/download-schemas.sh` fetches them. Running it
accepts ISO's licence, so that is for a person to decide.

```bash
dotnet test EVSimulatorApp.slnx -c Release
```

- **A skipped gate is not a passed one.** In the CI the job *macOS, if a runner is free* is green as well when
  there was no runner. It then carries the warning *macOS skipped*, and Swift was not tested.

## Ground rules

- **The codecs in `kotlin/`, `swift/` and `typescript/` are generated.** Change the emitter in
  `tools/EVSimulatorApp.Codegen/`, then run `regenerate.sh` of that port. Without a change in the emitter every
  file has to stay as it is.
- **The emitters fail loudly.** What they do not support is an error, never plausible output.
- **`vectors/` is generated too**, by explicit tests in `ISO15118ConformanceTests`. Every run signs anew, so
  restore the recordings in which only signatures changed, and always a whole request or response at once.
- **After `vectors/` comes the bridge.** `bridge/EVSimulatorApp.Bridge.Tests/Vectors/Bridge.events.json` is
  derived from it and has a regenerator of its own, `RegenerateTheCorpus`.
- **Kotlin and Swift change together.** Each has its own list of recordings. One that no test names is tested by
  nobody.
- **The phone is the car, never the station.** The ports have no SECC, by design.
- **The ports conclude what the C# car concludes**, including which signature form it was and whether a check was
  made at all.
- **The private keys in `vectors/` are test material** and there on purpose. No others belong in this repository.
- **ISO text and ISO schemas never enter the repository.** Cite the clause and paraphrase.
- **Submodules first.** A change in `libs/` is committed and pushed there before the pointer here moves.
- Shell scripts and `gradlew` keep LF line endings (`.gitattributes`). Everything is in English.
