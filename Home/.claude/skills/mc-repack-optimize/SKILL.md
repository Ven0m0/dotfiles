---
name: mc-repack-optimize
description: >
  Shrinks a PrismLauncher instance's mods (optionally resourcepacks/shaderpacks) with the mc-repack CLI
  (https://github.com/szeweq/mc-repack): minifies JSON/TOML, re-optimizes PNG/JPEG/OGG, recompresses NBT,
  strips BOMs and junk files, recompresses jar entries, without touching mod behavior. Use to optimize,
  shrink, compress, or speed up loading of mods/modpacks, or when mc-repack is named. Also on "make my
  modpack smaller", "reduce mod jar sizes", "why is this instance so bloated". Backs up originals first.
disable-model-invocation: true
allowed-tools: Read Write Edit Grep Glob Bash AskUserQuestion
metadata:
  version: "1.0.0"
  category: "workflow"
  tags: "minecraft, prismlauncher, mc-repack, optimization"
---

# mc-repack: optimize a PrismLauncher instance's mods

mc-repack re-packs `.jar`/`.zip` files: minifies JSON/TOML, re-optimizes PNG/JPEG/OGG, recompresses NBT, strips BOM/comments and editor junk (`.psd`, `.blend`), and picks stored-vs-deflated per entry. It never touches `.class` files or mod logic. Typical result: 5-15% smaller per jar.

## 1. Check the binary

```bash
mc-repack --version
```

If missing, stop and tell the user to install it (`cargo install mc-repack`, an AUR package if one exists, or the release binary from https://github.com/szeweq/mc-repack/releases/latest placed on PATH). Do not auto-install.

## 2. Get the target path

The user supplies either the `mods` folder or the instance root (`~/.local/share/PrismLauncher/instances/<name>`; Flatpak Prism: `~/.var/app/org.prismlauncher.PrismLauncher/data/PrismLauncher/instances/<name>`); resolve `.minecraft/mods`, `minecraft/mods` (old MultiMC), or `mods` under a root, in that order. Do not scan `instances/` to guess one.

## 3. Run the repack

Resolve the mods folder, back up originals to a timestamped `mods-backup-<stamp>` sibling, run `mc-repack jars` into a temp dir with a CSV report, and only then copy the jars over `mods/`. Never delete the backup.

```bash
P="<instance or mods folder>"; P=$(realpath -- "$P")
if [[ ${P##*/} == mods ]]; then M=$P
else for c in "$P/.minecraft/mods" "$P/minecraft/mods" "$P/mods"; do [[ -d $c ]] && M=$c && break; done; fi
[[ -n ${M:-} ]] || { echo "no mods folder under $P"; exit 1; }
M=$(realpath -- "$M"); n=$(ls "$M"/*.jar 2>/dev/null | wc -l); echo "$n jar(s) in $M"; (( n > 0 )) || { echo "nothing to repack"; exit 1; }

stamp=$(date +%Y%m%d-%H%M%S); parent=$(dirname -- "$M")
backup="$parent/mods-backup-$stamp"; out=$(mktemp -d -t "mc-repack-out-$stamp.XXXXXX"); report="$parent/mc-repack-report-$stamp.csv"
cp -a -- "$M" "$backup"
mc-repack jars --in "$M" --out "$out" -r "$report" || { echo "mc-repack failed; originals in $M untouched, backup at $backup"; exit 1; }
n=$(find "$out" -type f \( -name '*.jar' -o -name '*.zip' \) | wc -l); (( n > 0 )) || { echo "no output in $out; originals untouched"; exit 1; }
find "$out" -type f \( -name '*.jar' -o -name '*.zip' \) -exec cp -f -t "$M" {} +
echo "$n repacked jar(s) copied into $M; backup: $backup"
awk -F, 'NR==1{for(i=1;i<=NF;i++){if($i=="old_size")o=i;if($i=="new_size")w=i};next} {O+=$o;W+=$w;n++} END{if(O>0)printf "Saved: %.2f MB (%.1f%% smaller) across %d file(s). Report: '"$report"'\n",(O-W)/1048576,(1-W/O)*100,n}' "$report"
```

Run it as one block (the `exit`s abort the block, not your shell, when run via `bash -c`). Add these to the `mc-repack jars` line only when the user asks:

- `-z <1-255>`: Zopfli iteration count; smaller output, much slower.
- `-d`: keep jar directory entries (a few mods enumerate them at runtime).
- `-b`: also apply mc-repack's built-in junk-file blacklist.
- `-c <path>`: use a specific `mc-repack.toml`.
- Dry run: run only the first three lines (resolve folder, count jars) and stop.

Report the before/after summary in plain terms (MB saved, % reduction), not just "done".

## 4. If something looks wrong

- mc-repack exits non-zero: the block stops before touching `mods/`; originals are intact.
- Instance will not launch or one mod misbehaves: restore that jar (or the folder) from `mods-backup-<stamp>`. Do not hand-debug mc-repack output.
- A mod that fails only after repacking, with no other error, probably self-verifies its jar hash (rare). Restore it and leave it unrepacked.

## Tuning (only on request)

mc-repack reads `mc-repack.toml` from the mods folder (or `-c <path>`). `mc-repack check --config <mods-folder>` writes defaults or validates the existing file. Defaults suit routine use.

```toml
[json]
remove_underscored = true   # drop "_comment"-style keys

[toml]
strip_strings = true        # strip whitespace inside string values

[jar]
keep_dirs = false           # persisted -d
use_zopfli = false

[nbt]
use_zopfli = false

[png]
use_zopfli = true

blacklist = []              # extra filenames/globs to drop from repacked jars
```

## Scope

Targets `mods/` by default. `resourcepacks/` and `shaderpacks/` repack the same way (same commands, different `M`; they are not named `mods`, so set `M` directly) and gain proportionally more; offer it only on request. Never repack `versions/`, `libraries/`, or the game client jar: PrismLauncher manages and verifies them.
