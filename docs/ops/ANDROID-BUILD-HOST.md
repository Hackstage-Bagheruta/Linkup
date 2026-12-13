# Android build host rules (Vibe crew, shared 14 GB box)

Task 81181860 ANDROID-GRADLE-DAEMON-ISOLATION. Read this before running `android/gradlew` on the
shared build host. It exists because six builds were lost to one command — `./gradlew --stop` —
that the flock build lock does **not** cover.

## 1. What went wrong

Several lanes build the same repository on one 14 GB machine. The crew rule is
`flock $HOME/.cache/linkup-gradle.lock -c "./gradlew …"`, which serialises *builds*. But every lane
shares one Gradle user home (`~/.gradle`), and therefore one **daemon registry**, so:

```
lane A: ./gradlew :app:testDebugUnitTest        (running, holding the flock)
lane B: ./gradlew --stop                        (not covered by the flock)
lane A: FAILURE: Gradle build daemon has been stopped: stop command received
```

`--stop` stops every Gradle daemon registered for that user home, i.e. everyone's. The build dies
mid-compile and the lane has to start over. It happened twice to one lane and four times across the
crew before this was written down.

## 2. Measured: what each option costs

Same worktree, same commands, `JAVA_HOME=$HOME/.local/share/jvm/jdk-17`, `ANDROID_HOME=$HOME/Android/Sdk`,
`--offline -Dorg.gradle.jvmargs=-Xmx2048m`, all under the flock, timings from `date +%s%3N` around
each invocation (`$HOME/.cache/gradle-iso/measure.log`):

| Scenario | Warm reusable daemon | `--no-daemon` | After `--stop` (what lanes pay today) |
|---|---|---|---|
| `:app:help` (configuration only) | 0.76 s / 0.74 s | 7.09 s / 7.00 s | — |
| one unit-test class (source touched) | 1.51 s / 0.92 s | 8.04 s / 8.32 s | 9.55 s |
| full `:app:testDebugUnitTest` | 14.7 s | 22.8 s | **79.4 s** |

So the fixed cost of not reusing a daemon is **≈ +6.3 s of JVM + configuration per invocation**
(+8.1 s on the full suite, +55 %). The last column is the honest baseline for this crew: because the
standing rule is "stop the daemon after every build", lanes today already pay the cold start — 79.4 s
for a full suite, not 14.7 s.

## 3. The finding that changed the fix

**`--no-daemon` does not make a build unkillable.** With `-Dorg.gradle.jvmargs` set (we need the
2 GB cap), Gradle forks the build into a *single-use daemon*; that process is registered in the
shared user home exactly like a reusable one, so anyone's `--stop` still kills it. Measured:

```
MODE daemon-mode   → "Gradle build daemon has been stopped: stop command received"  RC=1
MODE nodaemon-mode → "Gradle build daemon has been stopped: stop command received"  RC=1
```

(`$HOME/.cache/gradle-iso/survival.log`, build started, `--stop` issued from a second worktree 12 s
later.) So the recommendation "no daemon means `--stop` has nothing to kill" does not hold; the
killing command itself had to be removed.

## 4. What this repo now does

1. **`org.gradle.daemon=false`** in `android/gradle.properties`. A build leaves **no parked daemon**
   — verified: after a build `jps -l | grep GradleDaemon` shows nothing new (the only daemon on the
   box during that check was another lane's, holding 1.3 GB idle, which is the RAM cost this
   removes). With 5–6 lanes, parking 2 GB each on a 14 GB box is untenable.
2. **`android/gradlew` refuses `--stop`** (and `-stop`). It prints why and exits 0, so a lane that
   habitually stops its daemon now gets a message instead of a dead build. There is nothing left to
   stop: builds do not park daemons.

Both are structural — they do not depend on anyone remembering a rule. Verified the way the failure
actually appeared: with the guard in place, a build holding the flock completed
**BUILD SUCCESSFUL in 7s (RC=0)** while a second worktree ran `./gradlew --stop`, which printed the
refusal instead of killing it.

Net effect versus today's workflow: **79.4 s → 22.8 s** for a full suite, no idle daemons, and the
class of failure is gone rather than mitigated.

## 5. Rules for lanes (unchanged except for `--stop`)

```bash
export TMPDIR=$HOME/.cache/tmp
export JAVA_HOME=$HOME/.local/share/jvm/jdk-17
export ANDROID_HOME=$HOME/Android/Sdk
# android/local.properties: sdk.dir=$HOME/Android/Sdk

set -o pipefail
flock $HOME/.cache/linkup-gradle.lock -c \
  "cd <worktree>/android && JAVA_HOME=$JAVA_HOME ANDROID_HOME=$ANDROID_HOME TMPDIR=$TMPDIR \
   ./gradlew --offline --console=plain -Djava.io.tmpdir=$TMPDIR -Dorg.gradle.jvmargs=-Xmx2048m \
   :app:testDebugUnitTest"
```

- One JVM-heavy build per lane at a time; hold the flock (it is taken in milliseconds, so waiting is
  cheap compared with a restart).
- **Do not run `--stop`** — it is refused now, and it was never needed: builds do not leave daemons.
  To kill a genuinely stuck daemon, `jps -l | grep GradleDaemon` and signal only a PID you own.
- Wait if `free -g` shows under ~2 GB available; report rather than thrashing.
- CI is unaffected: `.github/workflows/ci.yml` runs `./android/gradlew -p android …` once per job, so
  `org.gradle.daemon=false` costs it nothing and no `--stop` is involved.

## 6. Rejected fallback: per-lane `GRADLE_USER_HOME`

Isolating the daemon registries per lane would also stop the cross-kill, but it costs every lane its
own dependency cache (we build `--offline`, so an empty user home cannot resolve dependencies without
seeding it, e.g. `GRADLE_RO_DEP_CACHE` pointed at the shared cache), its own build cache, and one
extra forked build JVM per lane. On this box that is strictly worse than one shared user home with
no parked daemons and a refused kill switch. The budget, if it is ever revisited: ≤ 1 build JVM per
lane, ≤ 2 GB heap, zero *idle* daemons — which is exactly the state section 4 already produces.

## 7. How to re-verify the claims

```bash
# no daemon left behind by a build of this repo
jps -l | grep GradleDaemon || echo "nothing parked"
# the kill switch is refused
./android/gradlew --stop            # prints the refusal, exit 0
```
