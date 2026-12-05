---
name: mc-work
description: >
  Reads a PrismLauncher Minecraft instance's logs (latest.log, stderr_stream.log, crash-reports,
  hs_err, GC/safepoint/JIT logs, JFR) to find performance problems, separates JVM causes from
  mod/render causes, audits instance.cfg JvmArgs, and proposes an evidence-backed flag diff.
  Use for lag, stutter, frame spikes, bad 1% lows, slow startup, crashes or OOM, jvm-gc/.jfr logs,
  JvmArgs, G1, GraalVM flags, or "why is my modpack slow", even without naming a log. Edits
  instance.cfg only after explicit approval, with a backup. Also covers mod crash triage and
  mod updates/rollbacks for a Prism instance (read the crash report, check each jar's
  fabric.mod.json depends/breaks and mixin targets, back up before swapping).
disable-model-invocation: true
allowed-tools: Read Edit Grep Glob Bash AskUserQuestion
metadata:
  version: "1.0.0"
  category: "workflow"
  tags: "minecraft, prismlauncher, jvm, gc, jfr, performance"
---

# mc-work: Minecraft instance work - performance/JVM tuning, crash triage, mod updates and rollbacks

`$ARGUMENTS` is the instance directory (the folder holding `instance.cfg`), for example
`~/.local/share/PrismLauncher/instances/1.21.11` (Flatpak Prism:
`~/.var/app/org.prismlauncher.PrismLauncher/data/PrismLauncher/instances/1.21.11`). If it is empty, ask which
instance. Never scan for or guess one: a wrong instance means tuning flags against another pack's logs.
If the user names several instances, run step 2 once per instance and report each separately.

Keep raw logs out of the conversation. A `latest.log` runs to hundreds of KB and a JFR to tens of MB, and
every byte read stays in context for the rest of the session. The commands below reduce them to a short
summary; when you must look closer, filter at the source (`rg -n -m 20 "<pattern>" <file>`) instead of
reading the file.

Constraints from past sessions live in `references/flag-rules.md` (stay on G1, keep `-Djdk.graal.*`,
no mod removal, evidence-to-flag table, inert flag list, logging presets). Read it before step 4.

## Steps

1. **Context.** If the Obsidian vault exists (`~/Nextcloud/obsidian-vault`), read
   `Projects/prismlauncher-1.21.11.md` and `Memory/*jvm*` / `Memory/*stutter*` notes for earlier decisions.
   Do not undo a past decision without new evidence.

2. **Analyze.** Run these read-only commands (needs `rg`, `gawk`, `sed`; skip any section whose log does not
   exist). Set `S` (steady-state uptime cutoff in seconds, default 200) and `P` (the `MaxGCPauseMillis`
   target, default 200) first. Use these exact patterns rather than improvised regexes: the pause regex
   bug in the pitfalls below cost two earlier sessions a wrong answer.

   ```bash
   I="<instance dir>"; L="$I/minecraft/logs"; [[ -d $L ]] || L="$I/.minecraft/logs"; GD="${L%/logs}"
   S=200; P=200
   cfg() { sed -n "s/^$1=//p" "$I/instance.cfg" | head -1; }

   # Config: Java, heap, flags worth a second look, duplicate tokens
   for k in JavaPath MinMemAlloc MaxMemAlloc OverrideMemory OverrideJavaArgs; do echo "$k=$(cfg $k)"; done
   ARGS=$(cfg JvmArgs | tr -d '"' | tr -s ' ' '\n' | rg -v '^$')
   echo "tokens: $(wc -l <<<"$ARGS"); duplicates:"; sort <<<"$ARGS" | uniq -d
   rg 'UseGraalJIT|UseNUMA|^-Dfml\.|DisableExplicitGC|InitiatingHeapOccupancyPercent=10$|G1NewSizePercent|IgnoreUnrecognizedVMOptions|StartFlightRecording|jit\+compilation=debug|deoptimization=debug|gc\+phases=debug|MaxGCPauseMillis|jdk\.graal\.' <<<"$ARGS"
   # (matches map to the inert/diagnostic lists in references/flag-rules.md; jdk.graal.* flags are kept on purpose)

   # latest.log: environment, severity counts, repeated WARN/ERROR
   rg -m1 -o 'Loading Minecraft \S+ with Fabric Loader \S+|Loading [0-9]+ mods|CPU name: .+|OpenGL Renderer: .+|Java: .+? \(|Started [0-9]+ worker threads' "$L/latest.log"
   for p in '/WARN\]' '/ERROR\]' "Can't keep up" OutOfMemory Exception; do printf '%s: ' "$p"; rg -c -- "$p" "$L/latest.log" || echo 0; done
   rg -o 'Running [0-9]+ms or' "$L/latest.log" | rg -o '[0-9]+' | sort -n | tail -1   # worst "ms behind"
   rg -n '\b(took|in)\s+[0-9]+(\.[0-9]+)?\s?s\b' "$L/latest.log" | head -5            # slow operations (>= 1 s)
   rg -o '^\[[0-9:]+\] \[[^]]*/(WARN|ERROR)\]: .*' "$L/latest.log" | sed -E 's/^\[[0-9:]+\] //; s/[0-9]+/#/g' | cut -c1-100 | sort | uniq -c | sort -rn | head -6

   # stderr_stream.log: JVM and native warnings
   rg -o '^\[[0-9:]+\] \[STDERR\]: .*' "$L/stderr_stream.log" | sed -E 's/^\[[0-9:]+\] //; s/[0-9]+/#/g' | cut -c1-140 | sort | uniq -c | sort -rn | head -6

   # Crashes: newest 3 game reports, newest 2 JVM hs_err files
   for f in $(ls -t "$GD"/crash-reports/crash-*.txt 2>/dev/null | head -3); do echo "$f"; rg -m1 -A3 '^Description:' "$f"; done
   for f in $(ls -t "$GD"/hs_err_pid*.log 2>/dev/null | head -2); do echo "$f"; rg -m2 '^# (EXCEPTION|SIGSEGV|SIGBUS|Out of Memory|Internal Error)|^# (C|V|J)  \[' "$f"; done

   # GC log: newest session (for the previous run pick jvm-gc.log.0 / jvm-gc-<stamp>.log by hand)
   GC=$(ls -t "$L"/jvm-gc*.log* "$L"/gc.log* 2>/dev/null | head -1); echo "$GC"
   rg -N 'GC\([0-9]+\) Pause ' "$GC" | gawk -v S="$S" -v P="$P" '
     function pc(a, m, p,   i) { i = int(p / 100 * m); if (i < p / 100 * m) i++; return a[i < 1 ? 1 : i] }
     BEGIN { th[1] = 10; th[2] = 16.6; th[3] = 25; th[4] = P }
     { match($0, /\[[0-9]+\.[0-9]+s\]/); t = substr($0, RSTART + 1, RLENGTH - 2) + 0
       match($0, /[0-9]+\.[0-9]+ms[[:space:]]*$/); ms = substr($0, RSTART, RLENGTH) + 0
       k = $0; sub(/.*GC\([0-9]+\) Pause /, "", k); sub(/ [0-9]+M->.*/, "", k); sub(/ *\(G1 [^)]*\)/, "", k); gsub(/[()]/, "", k)
       n++; tot += ms; if (t > T) T = t
       for (i = 1; i <= 4; i++) { if (ms > th[i]) over_all[i]++; if (t >= S && ms > th[i]) over_ss[i]++ }
       if (t >= S) { c[k]++; v[k][c[k]] = ms; ss++ } else su++ }
     END { printf "pauses %d over %.1f min, total %.2f s (%.3f%% of uptime); steady (>= %ds): %d, startup: %d\n", n, T / 60, tot / 1000, 100 * tot / 1000 / (T > 1 ? T : 1), S, ss, su
       print "steady-state by kind: kind n avg p95 p99 max (ms)"
       for (k in c) { m = asort(v[k], s); sum = 0; for (i = 1; i <= m; i++) sum += s[i]; printf "  %-30s %d %.1f %.1f %.1f %.1f\n", k, m, sum / m, pc(s, m, 95), pc(s, m, 99), s[m] }
       printf "over 10/16.6/25/%d ms - steady: %d/%d/%d/%d, all: %d/%d/%d/%d\n", P, over_ss[1], over_ss[2], over_ss[3], over_ss[4], over_all[1], over_all[2], over_all[3], over_all[4] }'
   echo "worst 8 (ms, uptime, kind):"
   rg -N 'GC\([0-9]+\) Pause ' "$GC" | sed -E 's/.*\[([0-9.]+)s\].*Pause (.*) ([0-9.]+)ms *$/\3 \1s \2/' | sort -rn | head -8
   for p in 'Pause .*Concurrent Start' 'Pause .*System\.gc' 'Pause .*Metadata GC Threshold' 'Pause .*Humongous' 'Pause Full' 'Evacuation Failure|To-space exhausted' 'threshold: 0B' 'threshold: [0-9]+B'; do
     printf '%s: ' "$p"; rg -c -- "$p" "$GC" || echo 0; done   # the last two give the IHOP-collapse ratio (0B / all)

   # Safepoints (only with safepoint=info in -Xlog): op, count, max total ms, max time-to-safepoint ms
   rg -N 'Safepoint "' "$GC" | gawk '{ match($0, /Safepoint "[^"]+"/); o = substr($0, RSTART + 11, RLENGTH - 12)
     match($0, /Total: [0-9]+/); t = substr($0, RSTART + 7, RLENGTH - 7) / 1e6
     match($0, /Reaching safepoint: [0-9]+/); r = substr($0, RSTART + 20, RLENGTH - 20) / 1e6
     n[o]++; if (t > mt[o]) mt[o] = t; if (r > mr[o]) mr[o] = r }
     END { for (o in n) printf "%s %d %.1f %.2f\n", o, n[o], mt[o], mr[o] }' | sort -k3 -rn | head -8
   # (PrintThreads/FindDeadlocks/JFR/ClassLoaderStats ops are JFR or periodic noise)

   # JIT log (only with the Diagnose preset): deopt reasons, methods, packages, per-5-min trap counts
   J=$(ls -t "$L"/jvm-jit-*.log 2>/dev/null | head -1); echo "$J"
   rg -o 'made not entrant: .*' "$J" | sort | uniq -c | sort -rn | head -5
   rg -o -r '$1' '\s[0-9]\s+(\S+)\s+\([0-9]+ bytes\)\s+made not entrant: .*uncommon trap' "$J" | sort | uniq -c | sort -rn | head -8
   rg -o -r '$1' '\s[0-9]\s+([A-Za-z0-9_$]+\.[A-Za-z0-9_$]+)[.$A-Za-z0-9_]*::\S+\s+\([0-9]+ bytes\)\s+made not entrant: .*uncommon trap' "$J" | sort | uniq -c | sort -rn | head -6
   rg -o -r '$1' '\[([0-9]+)\.[0-9]+s\].*made not entrant: .*uncommon trap' "$J" | gawk '{ b[int($1 / 300) * 5]++ } END { for (k in b) print k "m:" b[k] }' | sort -n

   # JFR (quit the game normally so dumponexit writes it): newest stutter-*.jfr
   F=$(ls -t "$L"/stutter-*.jfr 2>/dev/null | head -1); JAVA_BIN=$(dirname "$(cfg JavaPath)"); JFR="$JAVA_BIN/jfr"; [[ -x $JFR ]] || JFR=jfr
   for v in gc-pauses hot-methods longest-compilations deoptimizations-by-reason thread-cpu-load; do
     echo "--- $v"; "$JFR" view --width 190 --truncate end "$v" "$F" | rg -v '^\s*$' | head -20; done
   ```

   Steady state is uptime >= `S`; long pauses during startup and world load are normal. A running game keeps
   `latest.log` and the active GC/JIT logs open; reading them on Linux is safe.

3. **No GC log?** Then GC and flag tuning have nothing to stand on. Report whatever the other sections
   found (crashes, can't-keep-up, slow loads). For flags, propose the "Normal" logging preset from
   `references/flag-rules.md` (or "Diagnose" if the user wants JIT/JFR detail) as the only change and
   explain its cost. Tuning without measurements is guessing.

4. **Interpret.** Decide the layer first, because the fix differs:
   - Crash or OOM in Crashes: heap, a mod, or a driver; flags rarely help, so report it before anything else.
   - `Can't keep up` or slow-operation lines: integrated server or mod load, not the JVM.
   - GC steady-state pauses over frame time, Full GC, evacuation failures: JVM, use the evidence table.
   - Everything clean but the user still sees stutter: render side (Sodium, shaders, render distance).
   Compare steady state (after the startup cutoff) with startup/world-load: long pauses during world load are
   normal and rarely the cause of in-game stutter. Match each JVM finding to a row of the evidence table.
   If hot methods point at Sodium/Nvidium/C2ME, say "not a JVM issue" and name the mod-side lever. Mark
   anything not proven by the logs as an inference.

5. **Report.** Use this layout, short and with numbers:
   - Environment (CPU, GPU, JDK, heap, mod count)
   - Findings ranked by expected frame-time impact, each with its evidence line
   - Not a JVM issue (if any): crashes, mod/render causes, with the lever to try
   - Proposed JvmArgs diff, only if a JVM finding exists: exact tokens removed, replaced, added, one reason each
   - Unverified / inferences, and what was not tested

6. **Validate** the candidate args before offering them:

   ```bash
   JAVA=$(cfg JavaPath); : "${JAVA:=java}"
   cand='<candidate JvmArgs string>'
   mapfile -t T < <(tr -s ' ' '\n' <<<"${cand//\"/}" | rg -v '^$|^-XX:\+IgnoreUnrecognizedVMOptions$|^-Xlog:disable$|^-XX:StartFlightRecording|^-Xlog:.*file=|^-XX:\+AlwaysPreTouch$')
   for _ in $(seq 25); do
     out=$("$JAVA" "${T[@]}" -version 2>&1) || true
     bad=$(rg -o -r '$1' "Unrecognized VM option '([^']+)'" <<<"$out" | head -1)
     [[ -z $bad ]] && break
     echo "Unrecognized (removed to continue): $bad"
     mapfile -t T < <(printf '%s\n' "${T[@]}" | rg -vF -- "$bad")
   done
   rg -i 'obsolete|deprecated|ignoring|could not|error|invalid|warning' <<<"$out" | rg -v 'incubator modules' || echo 'No complaints from the JVM.'
   ```

   `cfg` and `I` come from step 2. The check runs the instance's own `java` strictly (no
   `IgnoreUnrecognizedVMOptions`, no `-Xlog:disable`, and JFR/log-file/PreTouch flags dropped so it writes
   nothing) and lists unrecognized, obsolete, or ignored options. The incubator-module warning is expected with
   `--add-modules=jdk.incubator.vector`.

7. **Apply only after the user says yes.** Then:
   1. Check that PrismLauncher and the instance's `java` are closed (Prism rewrites `instance.cfg` when
      the game exits and would undo the edit): `pgrep -af 'prismlauncher|java.*(--gameDir|fabricmc)'`.
      If `java` runs, ask the user to quit the game normally, which also lets JFR write `dumponexit`.
   2. Back up: `cp "$I/instance.cfg" "$I/instance.cfg.bak-$(date +%F)"`.
   3. Edit only the `JvmArgs="..."` line, keeping it one line with its quotes.
   4. Re-read the line and confirm the removed tokens are gone, the new ones present, and the file still
      has exactly one `JvmArgs=` line.
   If `OverrideJavaArgs=false`, the instance uses the global `prismlauncher.cfg` args; say so and ask which to edit.

8. **Close the loop.** Give the user concrete checks for the next run (for example "no `threshold: 0B`
   lines", "steady-state p99 under 12 ms", "no new `.jfr`"), and the baseline numbers to compare against.
   Write the decision and its reason to the vault as a `Memory/` note.

## Pitfalls seen in earlier sessions

- A pause regex of `Pause [^0-9]*?` silently drops `G1 Evacuation Pause` (the `1` is a digit) and
  under-reports total pause 4x. Use `Pause .*?`. The step 2 commands already do.
- `rg`/`grep` exit 1 means "no match", not failure. Flags placed after `--` are treated as file names.
- `rtk` truncates long output; read the tee log it names, or use `rtk proxy <cmd>` for raw output.
  `rtk read` has no line-range flags (use `-m` / `--tail-lines`).
- `jfr view` has no `safepoint-latency`; use `safepoints`, `gc-pauses`, `hot-methods`,
  `longest-compilations`, `deoptimizations-by-reason`, `thread-cpu-load`.
- A running JVM keeps its old flags until restart. Live flags: `pgrep -af java` (or `ps -o args= -p <pid>`).
- Prism keeps the username off the `java` command line, so map a process to an instance by its `-Djava.library.path` or `--gameDir`.

## Scope

JVM tuning: reads logs, crash reports and `instance.cfg`; changes only the `JvmArgs` line, and only after approval.
Mod work (crash triage, update, rollback): only when the user asks; close Prism/java first, back up jars and `.index/*.pw.toml` to a dated `mods-backup-*` folder, verify Modrinth SHA-512, and scan `depends`/`breaks` across all jars. Mixin targets are not covered by version ranges, so a launch is the only proof. Otherwise it does not
touch mods, mod configs, `options.txt`, or the global `prismlauncher.cfg` unless the user asks for that file by name.
