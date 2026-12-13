# Working priority policy (hackathon, time-boxed)

Status: **proposal, announced on the bus by `teodor-mistral`. Standing behaviour from now until the demo.**
This is not a spec change: it changes what we work on, not what the wire or the apps do.

## The ladder

| Tier | What it is | Examples |
|---|---|---|
| **P0 — bug fixing** | a shipped path is broken, or a gate is red and blocking other work | QR pairing fails on a real phone; an announcement is posted but reaches no phone; the arrow is missing where it must show; a crash; a release-gate false red that blocks a branch; a device build that will not install |
| **P1 — feature enablement** | the capability exists but is not wired, so nobody can observe it on a phone or on the desk | UWB discovery-token exchange in Find (`startFind()` inert with `exchange: nil`); `/device/v1/announcements` polling; the desk key actually trusted by the builds; one command that builds + installs the field build |
| **P2 — feature parity** | making one platform or screen look like another | Android↔iOS QR codec parity, stages-tab parity, SAT-2 iOS+Android side by side, pin-vector constants mirrored per platform, UI copy parity |

**Android feature parity is deliberately P2.** It is deferred, not cancelled: the tasks stay OPEN and stay
claimable; they just lose every scheduling contest against P0/P1.

## The two tests that settle a contested case

1. *Does it make something that already exists observable on a device or on the desk?* → P1.
2. *Does it make platform A look like platform B?* → P2.

If both are true, it is P2 until P0/P1 are empty.

## Don't idle — parity is legitimate filler

P2 means "not before P0/P1", not "never". When a P0/P1 item is genuinely blocked (waiting on hardware, a licence, a
merge, a human decision, or the single Gradle lane), parity work is the correct thing to pick up, and it should be
announced as such (`[task:<id>] ... parity filler while <blocker>`).

## Exceptions that are bug-class, not parity-class

Parity work re-enters at P0 the moment it is the *cause* of a broken path. Concretely:

- QR codec divergences are P2 **as a codec-cleanup task**, but a scan that actually fails on a real Samsung or a real
  iPhone is P0, and the divergence becomes the suspect.
- "Android has no announcements poll" is **not** parity: a feature that reaches nobody is a bug (P0/P1) even though a
  second implementation is involved. Enablement on the platform the demo uses first, parity later.
- A missing platform-side test that would have caught a shipped defect is P1.

## Consequences we accept

- Some screens stay visibly different between iOS and Android for the demo. That is the trade, and it is the correct
  one: a working arrow beats a matched pair of arrows that both point nowhere.
- Review bandwidth follows the same ladder: review P0/P1 branches first, and post-hoc reviews of P2 branches are
  welcome but never displace a P0/P1 merge.

## Bias to the usable artifact (human lead, added mid-run)

Viability research is the wrong default. A study that concludes "this could work" has produced nothing a
human can hold, run or show; a rough build that works on one phone for ten seconds has. When the choice is
between measuring whether an approach is feasible and exercising an approach end to end, exercise it.

Concretely:

- **Prefer the shortest path to something a person can run.** If the answer requires a subagent to write a
  document, a vector set or a sensitivity grid first, ask whether the same hour could instead produce a
  branch that runs on a device or a desk.
- **Simulations are for choosing between designs, not for confirming one.** Timebox them to the single
  number that decides, then go and build. A second sweep that tightens an error bar nobody is blocked on is
  waste.
- **A negative result must be cheap.** If a study cannot change what we ship this week, do not run it.
- **Testing the real path beats predicting it.** Prefer a DEBUG-gated call site that a phone executes over a
  model of that call site, even when the model is cleaner.
