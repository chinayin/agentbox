#!/usr/bin/env bash
# Self-test: no docker, no network, writes only under mktemp. Covers entrypoint guards, template
# consistency, mise/lock agreement and image-structure invariants (each one a past incident).
# Exit codes: 0 all pass / 1 failures
# ok/bad always return 0, so `test && ok || bad` never falls into bad by accident.
# shellcheck disable=SC2015

set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0

ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1 -- ${2:-}"; FAIL=$((FAIL+1)); }
group() { echo; echo "== $1"; }

ENTRY="$ROOT/entrypoint.sh"
DF="$ROOT/Dockerfile"
DEMO_TOML="$ROOT/examples/demo/config.toml"
DEMO_ENV="$ROOT/examples/demo/env.example"
DP_SRC="$ROOT/.claude/skills/deploy/scripts/deploy.sh"

# Controlled PATH: cc-connect is a stub; only python3 (>= 3.11 for tomllib) is linked in, never its
# whole directory, which may contain real CLIs and break "not installed" assertions.
python3 -c 'import tomllib' 2>/dev/null || { echo "Error: python3 >= 3.11 required (tomllib)" >&2; exit 2; }
mkdir -p "$TMP/bin"
ln -s "$(command -v python3)" "$TMP/bin/python3"
printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/cc-connect"; chmod +x "$TMP/bin/cc-connect"
BASE_PATH="$TMP/bin:/usr/bin:/bin"

# Minimal working instance
setup_instance() {
	local dir="$1"
	mkdir -p "$dir/state" "$dir/ws"
	echo placeholder > "$dir/ws/README"
	cat > "$dir/config.toml" <<'TOML'
[[projects]]
name = "t"
[projects.agent]
type = "claudecode"
[projects.agent.options]
work_dir = "${WORK_DIR}"
[[projects.platforms]]
type = "feishu"
[projects.platforms.options]
app_id = "${FEISHU_APP_ID}"
TOML
}

# File mode as octal. GNU stat first, BSD second: GNU `stat -f %Lp` does not fail, it prints
# filesystem fields, so the BSD-first order passed on macOS and failed on the Linux CI runner
# (2026-09-11, first CI run of the import-instance group). collect.sh already uses this order.
fmode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }

# Run the entrypoint in passthrough mode: full prechecks, then exec into the cc-connect stub
run_entry() {
	local dir="$1"; shift
	env -i PATH="$BASE_PATH" HOME="$dir/state" WORK_DIR="$dir/ws" AGENTBOX_CONFIG="$dir/config.toml" \
		"$@" bash "$ENTRY" --stub 2>&1
}

# TOML helpers: placeholder names / agent.type per project
toml_placeholders() {
	python3 - "$1" <<'PY'
import re, sys, tomllib
def walk(n):
    if isinstance(n, str): yield n
    elif isinstance(n, dict):
        for v in n.values(): yield from walk(v)
    elif isinstance(n, list):
        for v in n: yield from walk(v)
names = set()
for s in walk(tomllib.load(open(sys.argv[1], "rb"))):
    names.update(re.findall(r"\$\{([A-Za-z_][A-Za-z0-9_]*)\}", s))
print("\n".join(sorted(names)))
PY
}
toml_agent_types() {
	python3 - "$1" <<'PY'
import sys, tomllib
for p in tomllib.load(open(sys.argv[1], "rb")).get("projects", []):
    t = (p.get("agent") or {}).get("type")
    if isinstance(t, str): print(t)
PY
}

# ---------- entrypoint usage ----------
group "entrypoint usage"
out="$(bash "$ENTRY" --help 2>&1)"; rc=$?
[ $rc -eq 0 ] && ok "--help exits 0" || bad "--help exits 0" "rc=$rc"
case "$out" in *"Mount contract"*) ok "--help includes the mount contract" ;; *) bad "--help includes the mount contract" "not present" ;; esac
out="$(bash "$ENTRY" --version 2>&1)"
case "$out" in agentbox*) ok "--version prints the version" ;; *) bad "--version prints the version" "got ${out}" ;; esac

# ---------- template consistency ----------
group "config template consistency"
python3 -c 'import sys,tomllib; tomllib.load(open(sys.argv[1],"rb"))' "$DEMO_TOML" 2>/dev/null \
	&& ok "demo.toml is valid TOML" || bad "demo.toml is valid TOML" "parse failed"

# Every placeholder in the template must be provided by env.example (WORK_DIR comes from the image)
want="$(toml_placeholders "$DEMO_TOML" | grep -vx WORK_DIR)"
have="$(grep -oE '^[A-Za-z_][A-Za-z0-9_]*=' "$DEMO_ENV" | tr -d '=' | sort -u)"
missing="$(comm -23 <(echo "$want") <(echo "$have"))"
[ -z "$missing" ] && ok "every template placeholder is provided by examples/demo/env.example" \
	|| bad "every template placeholder is provided by examples/demo/env.example" "missing: $(echo "$missing" | tr '\n' ' ')"

# Every other example is held to the same placeholder contract as the demo.
for ex in "$ROOT"/examples/*/; do
	exn="$(basename "$ex")"; [ "$exn" != demo ] || continue
	python3 -c 'import sys,tomllib; tomllib.load(open(sys.argv[1],"rb"))' "$ex/config.toml" 2>/dev/null \
		&& ok "examples/${exn}/config.toml is valid TOML" || bad "examples/${exn}/config.toml is valid TOML" "parse failed"
	want="$(toml_placeholders "$ex/config.toml" | grep -vx WORK_DIR)"
	have="$(grep -oE '^[A-Za-z_][A-Za-z0-9_]*=' "$ex/env.example" | tr -d '=' | sort -u)"
	missing="$(comm -23 <(echo "$want") <(echo "$have"))"
	[ -z "$missing" ] && ok "every placeholder in examples/${exn}/config.toml is provided by its env.example" \
		|| bad "every placeholder in examples/${exn}/config.toml is provided by its env.example" "missing: $(echo "$missing" | tr '\n' ' ')"
done

# The commented project block must be valid TOML once uncommented and add exactly one more agent.type
# on top of whatever active projects the demo already has (a deployer may legitimately have added some).
base="$(toml_agent_types "$DEMO_TOML" 2>/dev/null | wc -l | tr -d ' ')"
{ cat "$DEMO_TOML"; sed -n '/^# \[\[projects\]\]/,$p' "$DEMO_TOML" | sed 's/^# \{0,1\}//'; } > "$TMP/two.toml"
n="$(toml_agent_types "$TMP/two.toml" 2>/dev/null | wc -l | tr -d ' ')"
[ "$n" = "$((base + 1))" ] && ok "the commented project template is valid once uncommented and adds one agent.type" \
	|| bad "the commented project template is valid once uncommented and adds one agent.type" "active=$base, with template=$n"

# ---------- entrypoint prechecks ----------
group "entrypoint prechecks"
setup_instance "$TMP/i1"

out="$(env -i PATH="$BASE_PATH" HOME="$TMP/i1/state" WORK_DIR="$TMP/i1/ws" \
	AGENTBOX_CONFIG="$TMP/nope.toml" bash "$ENTRY" --stub 2>&1)"; rc=$?
[ $rc -eq 2 ] && ok "missing config exits 2" || bad "missing config exits 2" "rc=$rc"
case "$out" in *"not found; mount /agent/config.toml"*) ok "missing config reports clearly" ;; *) bad "missing config reports clearly" "$out" ;; esac

out="$(run_entry "$TMP/i1" FEISHU_APP_ID=x)"; rc=$?
[ $rc -eq 0 ] && ok "passes when every placeholder is set" || bad "passes when every placeholder is set" "rc=$rc / $out"

out="$(run_entry "$TMP/i1")"; rc=$?
[ $rc -eq 2 ] && ok "missing placeholder exits 2" || bad "missing placeholder exits 2" "rc=$rc"
case "$out" in *FEISHU_APP_ID*) ok "missing placeholder lists the variable names" ;; *) bad "missing placeholder lists the variable names" "$out" ;; esac
case "$out" in *WORK_DIR*) bad "a placeholder that is set must not be reported missing" "$out" ;; *) ok "a placeholder that is set is not reported missing" ;; esac

# ${...} inside comments is not a placeholder
setup_instance "$TMP/i2"
echo '# foo = "${NOT_REAL}"' >> "$TMP/i2/config.toml"
out="$(run_entry "$TMP/i2" FEISHU_APP_ID=x)"; rc=$?
[ $rc -eq 0 ] && ok "a placeholder inside a comment does not count" || bad "a placeholder inside a comment does not count" "rc=$rc / $out"

# invalid TOML
setup_instance "$TMP/i3"
echo 'broken = "x' >> "$TMP/i3/config.toml"
out="$(run_entry "$TMP/i3" FEISHU_APP_ID=x)"; rc=$?
[ $rc -eq 2 ] && ok "invalid TOML exits 2" || bad "invalid TOML exits 2" "rc=$rc"
case "$out" in *"invalid TOML"*) ok "invalid TOML reports clearly" ;; *) bad "invalid TOML reports clearly" "$out" ;; esac

# state not writable
setup_instance "$TMP/i4"; chmod 500 "$TMP/i4/state"
out="$(run_entry "$TMP/i4" FEISHU_APP_ID=x)"; rc=$?
chmod 700 "$TMP/i4/state"
[ $rc -eq 2 ] && ok "an unwritable state volume exits 2" || bad "an unwritable state volume exits 2" "rc=$rc"
case "$out" in *UID*) ok "the unwritable error mentions a UID mismatch" ;; *) bad "the unwritable error mentions a UID mismatch" "$out" ;; esac

# workspace missing
setup_instance "$TMP/i5"; rm -rf "$TMP/i5/ws"
out="$(run_entry "$TMP/i5" FEISHU_APP_ID=x)"; rc=$?
[ $rc -eq 2 ] && ok "a missing workspace exits 2" || bad "a missing workspace exits 2" "rc=$rc"

# Skills come from a manifest next to the config, installed into HOME by npx skills. A fake npx
# records the calls: what matters is the flags (one skill per add, agent name claude-code) and that
# an already-installed skill is skipped, because both have bitten us (docs/SKILLS.md).
mkdir -p "$TMP/bin"
cat > "$TMP/bin/npx" <<'FAKE'
#!/usr/bin/env bash
# Drains stdin the way the real npx does: without it the manifest loop looks fine here and only
# installs its first skill in a real container.
cat >/dev/null
echo "npx $*" >> "$NPX_LOG"
FAKE
chmod +x "$TMP/bin/npx"
# The image decides the agent: claude-code and pi read different skill directories, so the
# entrypoint picks by whichever CLI is present. Both fakes exist; PATH order is what a test varies.
printf '#!/usr/bin/env bash\nexit 0\n' > "$TMP/bin/claude"
mkdir -p "$TMP/pibin"; printf '#!/usr/bin/env bash\nexit 0\n' > "$TMP/pibin/pi"
# A pi image has npx but no claude, so pibin is a complete PATH of its own: putting $TMP/bin
# behind it would put claude back in reach and the detection would pick the wrong agent.
cp "$TMP/bin/npx" "$TMP/pibin/npx"
cp "$TMP/bin/cc-connect" "$TMP/pibin/cc-connect"
ln -sf "$(command -v python3)" "$TMP/pibin/python3"
chmod +x "$TMP/bin/claude" "$TMP/pibin/pi" "$TMP/pibin/npx" "$TMP/pibin/cc-connect"
setup_instance "$TMP/i6"
cat > "$TMP/i6/skills-lock.json" <<'LOCK'
{"version": 3, "skills": {
  "alpha": {"source": "owner/one", "skillPath": "skills/alpha/SKILL.md"},
  "beta":  {"source": "owner/two", "skillPath": "skills/beta/SKILL.md"}}}
LOCK
NPX_LOG="$TMP/npx.log"; : > "$NPX_LOG"
out="$(env -i PATH="$TMP/bin:$BASE_PATH" HOME="$TMP/i6/state" WORK_DIR="$TMP/i6/ws" \
	AGENTBOX_CONFIG="$TMP/i6/config.toml" NPX_LOG="$NPX_LOG" FEISHU_APP_ID=x bash "$ENTRY" --stub 2>&1)"; rc=$?
[ $rc -eq 0 ] && ok "an instance with a skill manifest still starts" || bad "an instance with a skill manifest still starts" "rc=$rc / $out"
[ "$(grep -c '^npx' "$NPX_LOG")" = 2 ] \
	&& ok "each skill in the manifest is added by its own npx call" || bad "each skill in the manifest is added by its own npx call" "$(cat "$NPX_LOG")"
grep -q -- '--yes skills add owner/one -g -s alpha -a claude-code -y' "$NPX_LOG" \
	&& ok "the add carries the skill name and the claude-code agent" || bad "the add carries the skill name and the claude-code agent" "$(cat "$NPX_LOG")"
mkdir -p "$TMP/i6/state/.claude/skills/alpha"
: > "$NPX_LOG"
env -i PATH="$TMP/bin:$BASE_PATH" HOME="$TMP/i6/state" WORK_DIR="$TMP/i6/ws" \
	AGENTBOX_CONFIG="$TMP/i6/config.toml" NPX_LOG="$NPX_LOG" FEISHU_APP_ID=x bash "$ENTRY" --stub >/dev/null 2>&1
[ "$(grep -c '^npx' "$NPX_LOG")" = 1 ] && ! grep -q ' alpha ' "$NPX_LOG" \
	&& ok "an already-installed skill is not fetched again" || bad "an already-installed skill is not fetched again" "$(cat "$NPX_LOG")"
# The fake npx installs nothing, so every skill in the manifest counts as failed: the summary and
# the marker are what an operator finds days later, when the startup log is out of the tail window.
rm -rf "$TMP/i6/state/.claude/skills"; : > "$NPX_LOG"
out="$(env -i PATH="$TMP/bin:$BASE_PATH" HOME="$TMP/i6/state" WORK_DIR="$TMP/i6/ws" \
	AGENTBOX_CONFIG="$TMP/i6/config.toml" NPX_LOG="$NPX_LOG" FEISHU_APP_ID=x bash "$ENTRY" --stub 2>&1)"
grep -q 'of 2 skills in the manifest are not installed' <<<"$out" \
	&& ok "a failed install is summarised at startup" || bad "a failed install is summarised at startup" "$out"
[ -s "$TMP/i6/state/.agents/.agentbox-skills-missing" ] \
	&& ok "a failed install leaves a marker in the state volume" || bad "a failed install leaves a marker in the state volume" "no marker"
mkdir -p "$TMP/i6/state/.claude/skills/alpha" "$TMP/i6/state/.claude/skills/beta"
env -i PATH="$TMP/bin:$BASE_PATH" HOME="$TMP/i6/state" WORK_DIR="$TMP/i6/ws" \
	AGENTBOX_CONFIG="$TMP/i6/config.toml" NPX_LOG="$NPX_LOG" FEISHU_APP_ID=x bash "$ENTRY" --stub >/dev/null 2>&1
[ ! -e "$TMP/i6/state/.agents/.agentbox-skills-missing" ] \
	&& ok "the marker is cleared once every skill is installed" || bad "the marker is cleared once every skill is installed" "marker still there"
rm -rf "$TMP/i6/state/.claude/skills"

# The pi image carries no claude binary: same manifest, different agent and directory.
rm -rf "$TMP/i6/state/.claude/skills" "$TMP/i6/state/.pi"; : > "$NPX_LOG"
printf '{"version": 1, "skills": {"alpha": {"source": "owner/one"}}}\n' > "$TMP/i6/skills-lock.json"
env -i PATH="$TMP/pibin:/usr/bin:/bin" HOME="$TMP/i6/state" WORK_DIR="$TMP/i6/ws" \
	AGENTBOX_CONFIG="$TMP/i6/config.toml" NPX_LOG="$NPX_LOG" FEISHU_APP_ID=x bash "$ENTRY" --stub >/dev/null 2>&1
grep -q -- '-a pi' "$NPX_LOG" && ! grep -q -- '-a claude-code' "$NPX_LOG" \
	&& ok "the pi image installs skills for pi, not claude-code" || bad "the pi image installs skills for pi, not claude-code" "$(cat "$NPX_LOG")"
mkdir -p "$TMP/i6/state/.pi/agent/skills/alpha"; : > "$NPX_LOG"
env -i PATH="$TMP/pibin:/usr/bin:/bin" HOME="$TMP/i6/state" WORK_DIR="$TMP/i6/ws" \
	AGENTBOX_CONFIG="$TMP/i6/config.toml" NPX_LOG="$NPX_LOG" FEISHU_APP_ID=x bash "$ENTRY" --stub >/dev/null 2>&1
[ ! -s "$NPX_LOG" ] && ok "a skill already installed for pi is not fetched again" || bad "a skill already installed for pi is not fetched again" "$(cat "$NPX_LOG")"
printf '{"version": 3, "skills": {"alpha": {"source": "owner/one"}, "beta": {"source": "owner/two"}}}\n' > "$TMP/i6/skills-lock.json"
rm -rf "$TMP/i6/state/.pi"

# A broken manifest must not take the agent down with it.
echo 'not json' > "$TMP/i6/skills-lock.json"
out="$(env -i PATH="$TMP/bin:$BASE_PATH" HOME="$TMP/i6/state" WORK_DIR="$TMP/i6/ws" \
	AGENTBOX_CONFIG="$TMP/i6/config.toml" NPX_LOG="$NPX_LOG" FEISHU_APP_ID=x bash "$ENTRY" --stub 2>&1)"; rc=$?
[ $rc -eq 0 ] && grep -q 'unreadable' <<<"$out" \
	&& ok "an unreadable manifest warns instead of killing the agent" || bad "an unreadable manifest warns instead of killing the agent" "rc=$rc / $out"
# No manifest at all is the common case and must stay silent.
NPX_LOG="$TMP/npx2.log"; : > "$NPX_LOG"
env -i PATH="$TMP/bin:$BASE_PATH" HOME="$TMP/i1/state" WORK_DIR="$TMP/i1/ws" \
	AGENTBOX_CONFIG="$TMP/i1/config.toml" NPX_LOG="$NPX_LOG" FEISHU_APP_ID=x bash "$ENTRY" --stub >/dev/null 2>&1
[ ! -s "$NPX_LOG" ] && ok "no manifest means no install attempt" || bad "no manifest means no install attempt" "$(cat "$NPX_LOG")"

# escape hatch
out="$(run_entry "$TMP/i1" AGENTBOX_PRECHECK=0)"; rc=$?
[ $rc -eq 0 ] && ok "PRECHECK=0 skips the prechecks" || bad "PRECHECK=0 skips the prechecks" "rc=$rc"

# command mode: no prechecks, works without a config
out="$(env -i PATH="$BASE_PATH" HOME="$TMP" bash "$ENTRY" true 2>&1)"; rc=$?
[ $rc -eq 0 ] && ok "command mode runs no prechecks" || bad "command mode runs no prechecks" "rc=$rc / $out"

# runner dispatch: serve runs prechecks and execs agentbox-serve run --config ...; unknown exits 2
printf '#!/bin/sh\necho "agentbox-serve $*"\nexit 0\n' > "$TMP/bin/agentbox-serve"
chmod +x "$TMP/bin/agentbox-serve"
out="$(run_entry "$TMP/i1" AGENTBOX_RUNNER=serve FEISHU_APP_ID=x)"; rc=$?
[ $rc -eq 0 ] && grep -q "agentbox-serve run --config $TMP/i1/config.toml --stub" <<<"$out" \
	&& ok "AGENTBOX_RUNNER=serve runs prechecks and dispatches to agentbox-serve run" \
	|| bad "AGENTBOX_RUNNER=serve runs prechecks and dispatches to agentbox-serve run" "rc=$rc / $out"
out="$(run_entry "$TMP/i1" AGENTBOX_RUNNER=bogus FEISHU_APP_ID=x)"; rc=$?
[ $rc -eq 2 ] && grep -q "unknown AGENTBOX_RUNNER=bogus" <<<"$out" \
	&& ok "unknown AGENTBOX_RUNNER exits 2" || bad "unknown AGENTBOX_RUNNER exits 2" "rc=$rc / $out"

# cn profile fills unset variables only; global exports nothing
mkdir -p "$TMP/prof"; printf '# c\nFOO_PROXY=https://cn.example\nBAR=b\n' > "$TMP/prof/cn.env"
out="$(env -i PATH="$BASE_PATH" HOME="$TMP" AGENTBOX_PROFILE=cn BAR=mine \
	bash -c 'sed "s|^PROFILE_DIR=.*|PROFILE_DIR='"$TMP/prof"'|" "'"$ENTRY"'" > "'"$TMP/entry.sh"'"; bash "'"$TMP/entry.sh"'" sh -c "echo \$FOO_PROXY:\$BAR"' 2>/dev/null)"
[ "$out" = "https://cn.example:mine" ] && ok "the cn profile fills only unset variables" || bad "the cn profile fills only unset variables" "got $out"
out="$(env -i PATH="$BASE_PATH" HOME="$TMP" bash "$TMP/entry.sh" sh -c 'echo "${FOO_PROXY:-unset}"' 2>/dev/null)"
[ "$out" = unset ] && ok "global exports no mirror variables" || bad "global exports no mirror variables" "got $out"

# ---------- home layer ----------
# home/ next to the config is laid out like ~ and copied into HOME on every start: declared files
# win, undeclared state stays, modes are fixed on the way in. Each assertion is one of those rules.
group "home layer"
setup_instance "$TMP/h1"
mkdir -p "$TMP/h1/home/.ssh" "$TMP/h1/home/.kube" "$TMP/h1/state/.ssh" "$TMP/h1/state/.kube"
printf 'Host git.example.test\n  IdentityFile ~/.ssh/deploy_key\n' > "$TMP/h1/home/.ssh/config"
printf 'fixture-private-key\n' > "$TMP/h1/home/.ssh/deploy_key"
printf 'apiVersion: v1\n' > "$TMP/h1/home/.kube/config"
chmod 644 "$TMP/h1/home/.ssh/deploy_key"
printf 'git.example.test ssh-ed25519 AAAA\n' > "$TMP/h1/state/.ssh/known_hosts"
printf 'stale\n' > "$TMP/h1/state/.kube/config"
out="$(run_entry "$TMP/h1" FEISHU_APP_ID=x)"; rc=$?
[ $rc -eq 0 ] && ok "an instance with a home layer starts" || bad "an instance with a home layer starts" "rc=$rc / $out"
[ "$(cat "$TMP/h1/state/.ssh/deploy_key" 2>/dev/null)" = fixture-private-key ] && [ -f "$TMP/h1/state/.ssh/config" ] \
	&& ok "declared files land at their ~ path" || bad "declared files land at their ~ path" "$(find "$TMP/h1/state" | tr '\n' ' ')"
[ "$(fmode "$TMP/h1/state/.ssh/deploy_key")" = 600 ] && [ "$(fmode "$TMP/h1/state/.ssh")" = 700 ] \
	&& ok "files land 0600 and directories 0700 whatever the host mode was" \
	|| bad "files land 0600 and directories 0700 whatever the host mode was" "key=$(fmode "$TMP/h1/state/.ssh/deploy_key") dir=$(fmode "$TMP/h1/state/.ssh")"
[ "$(cat "$TMP/h1/state/.kube/config")" = 'apiVersion: v1' ] && ok "a declared file overwrites what the state volume had" \
	|| bad "a declared file overwrites what the state volume had" "$(cat "$TMP/h1/state/.kube/config")"
[ -f "$TMP/h1/state/.ssh/known_hosts" ] && ok "runtime state the layer does not declare is left alone" \
	|| bad "runtime state the layer does not declare is left alone" "known_hosts gone"
case "$out" in *"home layer: 3 files"*) ok "the start log counts the applied files" ;; *) bad "the start log counts the applied files" "$out" ;; esac
setup_instance "$TMP/h2"
out="$(run_entry "$TMP/h2" FEISHU_APP_ID=x)"; rc=$?
if [ $rc -eq 0 ]; then
	case "$out" in *"home layer"*) bad "no home/ directory means no home layer step" "$out" ;; *) ok "no home/ directory means no home layer step" ;; esac
else
	bad "no home/ directory means no home layer step" "rc=$rc / $out"
fi

# ---------- contract consistency ----------
# The mount contract and the entrypoint's error text each exist in two places. Nothing but these
# checks keeps the copies in step, and smoke.sh only runs with docker, so drift there is silent.
group "contract consistency"

# README table vs the entrypoint's built-in help: the image's --help is what an operator actually reads.
readme_mounts="$(grep '^| `/' "$ROOT/README.md" | sed 's/^| `\([^`]*\)`.*/\1/' | sort)"
entry_mounts="$(sed -n '/^Mount contract:/,/^$/p' "$ENTRY" | grep '^  /' | awk '{print $1}' | sort)"
if [ -z "$readme_mounts" ] || [ -z "$entry_mounts" ]; then
	bad "README and entrypoint --help list the same mounts" "extraction found nothing; the table format changed"
elif [ "$readme_mounts" = "$entry_mounts" ]; then
	ok "README and entrypoint --help list the same mounts"
else
	bad "README and entrypoint --help list the same mounts" "$(diff <(echo "$readme_mounts") <(echo "$entry_mounts") | tr '\n' ' ')"
fi

# smoke.sh greps entrypoint's own wording; those lines are tagged `# entrypoint-text`.
entry_texts="$(sed -n 's/.*grep -q "\([^"]*\)".*# entrypoint-text$/\1/p' "$ROOT/scripts/smoke.sh")"
if [ -z "$entry_texts" ]; then
	bad "smoke.sh entrypoint-text expectations exist in entrypoint.sh" "no tagged line found; the tag was dropped"
else
	stale=""
	while IFS= read -r pattern; do
		grep -Fq "$pattern" "$ENTRY" || stale="${stale}${pattern} | "
	done <<< "$entry_texts"
	[ -z "$stale" ] && ok "smoke.sh entrypoint-text expectations exist in entrypoint.sh" \
		|| bad "smoke.sh entrypoint-text expectations exist in entrypoint.sh" "${stale}"
fi

# Every repo-relative path a doc names in backticks must exist. This is the cheap guard against the
# whole class of "the docs describe a file that was renamed or deleted". ROADMAP.md is excluded on
# purpose: it names files that are planned or already removed. runtime/ paths are not checked:
# that directory is gitignored and absent in a fresh clone, so the docs name it as a destination only.
doc_files=("$ROOT/README.md" "$ROOT/CLAUDE.md")
for f in "$ROOT"/docs/*.md "$ROOT"/docs/design/*.md; do
	case "$f" in */ROADMAP.md) continue ;; esac
	doc_files+=("$f")
done
doc_paths="$(grep -ohE '`[^` ]+`' "${doc_files[@]}" 2>/dev/null | tr -d '`' | sort -u | grep -E \
	'^((scripts|docs|examples|etc|\.github|\.claude)/[A-Za-z0-9._/-]*|mise\.(toml|lock|(claude|pi)\.(toml|lock))|Dockerfile|Makefile|docker-compose\.yaml|entrypoint\.sh|\.env\.example|\.dockerignore|\.gitignore|CLAUDE\.md|README\.md|SECURITY\.md|LICENSE)$')"
if [ -z "$doc_paths" ]; then
	bad "every repo path named in the docs exists" "extraction matched nothing; the filter broke"
else
	gone=""
	while IFS= read -r path; do
		[ -e "$ROOT/$path" ] || gone="${gone}${path} "
	done <<< "$doc_paths"
	[ -z "$gone" ] && ok "every repo path named in the docs exists" \
		|| bad "every repo path named in the docs exists" "${gone}"
fi

# docs/ is split by lifetime (CLAUDE.md): contract files state the present, record files are
# append-only, design drafts are unimplemented. Each file declares which it is on a line starting
# with "> " within its first three lines, so a reader (human or agent) never mistakes a draft for
# the current architecture. The design banner must literally say the design is unimplemented.
untagged=""
for f in "$ROOT"/docs/*.md "$ROOT"/docs/design/*.md; do
	tag="$(head -3 "$f" | grep -m1 '^> ' || true)"
	case "$f" in
	*/design/*) grep -q '未实现' <<<"$tag" || untagged="${untagged}${f#"$ROOT"/} " ;;
	*) grep -qE '^> (契约|记录)' <<<"$tag" || untagged="${untagged}${f#"$ROOT"/} " ;;
	esac
done
[ -z "$untagged" ] && ok "every docs file declares contract, record or unimplemented design in its banner" \
	|| bad "every docs file declares contract, record or unimplemented design in its banner" "$untagged"

# File credentials go through /agent/home (docs/CREDENTIALS.md section 2); the old one-file-per-mount
# form (/agent/kubeconfig:ro, /agent/ssh_key:ro, ...) must not reappear in the contract docs or the
# templates. ROADMAP and design drafts are excluded: they describe the old form as a pending change.
allowed_agent='^/agent/(config\.toml|skills-lock\.json|home|\.config\.toml\.lock)$'
contract_docs=()
for f in "${doc_files[@]}"; do
	case "$f" in */design/*) continue ;; esac
	contract_docs+=("$f")
done
# A leading non-path byte anchors the match so /state/.pi/agent/skills is not read as an /agent mount;
# the trailing dot strip handles a path ending a sentence.
stray="$(grep -ohE '(^|[^A-Za-z0-9./])/agent/[A-Za-z0-9._-]+' "${contract_docs[@]}" "$ROOT"/examples/*/* "$ROOT/docker-compose.yaml" 2>/dev/null \
	| sed -E 's#^[^/]##; s/\.$//' | sort -u | grep -vE "$allowed_agent" || true)"
[ -z "$stray" ] && ok "docs and templates mount nothing under /agent/ except config, skills-lock and home" \
	|| bad "docs and templates mount nothing under /agent/ except config, skills-lock and home" "$(tr '\n' ' ' <<<"$stray")"

# deploy.sh gates on placeholders locally, entrypoint.sh gates on them inside the container. If the
# two disagree, a deploy passes and the container then exits 2. Same config in, same names out.
cc="$TMP/cc.toml"
cat > "$cc" <<'TOML'
[[projects]]
name = "c"
[projects.agent.options]
work_dir = "${WORK_DIR}"
[projects.agent.options.env]
UPPER_NAME = "${UPPER_NAME}"
lower_key = "${lower_name}"
mixed = "prefix-${Mixed_9}-suffix"
[[projects.platforms]]
type = "feishu"
[projects.platforms.options]
app_id = "${FEISHU_APP_ID}"
TOML
ep_out="$(CONFIG="$cc" bash -c 'source <(sed -n "/^placeholders()/,/^}/p" "$1"); placeholders' _ "$ENTRY" 2>/dev/null | sort)"
dp_out="$(bash -c 'source <(sed -n "/^config_placeholders()/,/^}/p" "$1"); config_placeholders "$2"' _ "$DP_SRC" "$cc" 2>/dev/null | sort)"
[ -n "$ep_out" ] && [ "$ep_out" = "$dp_out" ] \
	&& ok "deploy.sh and entrypoint.sh extract the same placeholder names" \
	|| bad "deploy.sh and entrypoint.sh extract the same placeholder names" "entrypoint=[$ep_out] deploy=[$dp_out]"

# ---------- mise declaration vs lock ----------
group "mise toolchain declaration"
for f in mise.toml mise.lock mise.claude.toml mise.claude.lock mise.pi.toml mise.pi.lock; do
	[ -f "$ROOT/$f" ] && ok "${f} exists" || bad "${f} exists" "missing"
done

if python3 - "$ROOT" <<'PY'
import pathlib
import sys
import tomllib

root = pathlib.Path(sys.argv[1])
base = tomllib.loads((root / "mise.toml").read_text())
claude = tomllib.loads((root / "mise.claude.toml").read_text())
pi = tomllib.loads((root / "mise.pi.toml").read_text())
assert base["settings"]["lockfile"] is True
assert base["settings"]["registry_floating"] is False
assert base["settings"]["use_versions_host"] is False
assert base["tool_config"]["locked"] is True
# agent CLIs live only in their overlay: the shared toolchain carries no agent
assert "aqua:anthropics/claude-code" not in base["tools"]
assert "aqua:earendil-works/pi" not in base["tools"]
assert list(claude["tools"]) == ["aqua:anthropics/claude-code"]
assert list(pi["tools"]) == ["aqua:earendil-works/pi"]
# mise.toml holds update policy only; kubectl and helm must be prefix-bounded
def selector(value):
    return value if isinstance(value, str) else value["version"]
assert selector(base["tools"]["aqua:kubernetes/kubernetes/kubectl"]).startswith("prefix:1.")
assert selector(base["tools"]["aqua:helm/helm"]).startswith("prefix:")
for config in (base, claude, pi):
    for value in config["tools"].values():
        assert selector(value), "every tool needs a version selector"

def lock_key(name):
    return name.removeprefix("core:")
platforms_wanted = set(base["settings"]["lockfile_platforms"])
# mise records url/checksum only for download backends (aqua, github, gitlab, http). pipx is a
# language package installer: the lock pins its exact version and PyPI resolves the wheel at build
# time, so those entries legitimately carry no platform block (mise-lock docs, "strict mode").
# Keep this set to the backends actually declared; a new download backend must still lock urls.
url_exempt_backends = ("pipx:",)
for config, lock_name in ((base, "mise.lock"), (claude, "mise.claude.lock"), (pi, "mise.pi.lock")):
    lock = tomllib.loads((root / lock_name).read_text())
    assert lock["lockfile_version"] == 1
    declared = {lock_key(n) for n in config["tools"]}
    assert declared == set(lock["tools"]), (lock_name, declared ^ set(lock["tools"]))
    for tool_name, entries in lock["tools"].items():
        platforms = {}
        for entry in entries:
            assert entry["version"][0].isdigit(), (tool_name, entry["version"])
            platforms.update({
                key.removeprefix("platforms."): value
                for key, value in entry.items()
                if key.startswith("platforms.")
            })
        if tool_name.startswith(url_exempt_backends):
            continue
        assert platforms_wanted <= platforms.keys(), tool_name
        for platform in platforms_wanted:
            assert platforms[platform].get("url"), (tool_name, platform)
PY
then
	ok "mise config carries update policy only; lock pins exact versions and matches the toml"
else
	bad "mise config carries update policy only; lock pins exact versions and matches the toml" "TOML does not conform, or the lock and toml tool sets disagree"
fi

# arm64 builds are deferred, not abandoned (docs/ROADMAP.md row 1): release.yml builds amd64 only
# because emulating arm64 cost 85% of the build. The lock must keep resolving arm64 URLs anyway, so
# that re-enabling is one line in release.yml and not a lock regeneration. Dropping linux-arm64
# from lockfile_platforms would leave the assertion above green while quietly making that true.
grep -q 'lockfile_platforms = \["linux-x64", "linux-arm64"\]' "$ROOT/mise.toml" \
	&& ok "the lock still covers linux-arm64 even though it is not built" \
	|| bad "the lock still covers linux-arm64 even though it is not built" "re-enabling arm64 would need a lock regeneration"

# ---------- image structure invariants ----------
group "image structure invariants"

# mise bootstrap 的精确版本由 smoke.sh 对两个真实镜像验证。
grep -q 'mise install --system' "$DF" && ok "tools are installed in the system scope" || bad "tools are installed in the system scope" "missing"
grep -q 'mise reshim --system' "$DF" && ok "system shims are generated" || bad "system shims are generated" "missing"
grep -q '/usr/local/share/mise/shims' "$DF" && ok "PATH uses the system shims" || bad "PATH uses the system shims" "missing"
grep -q 'MISE_NOT_FOUND_AUTO_INSTALL=false' "$DF" && ok "mise auto-install is disabled at runtime" || bad "mise auto-install is disabled at runtime" "missing"
grep -q 'MISE_NOT_FOUND_SYSTEM_FALLBACK=false' "$DF" && ok "mise shims do not fall back to system tools" || bad "mise shims do not fall back to system tools" "missing"
grep -q 'MISE_OFFLINE=true' "$DF" && ok "mise is forced offline at runtime" || bad "mise is forced offline at runtime" "missing"
# DISABLE_UPDATES is Claude Code's switch; it belongs to the claude stage, not to the shared base or pi
stage_has() { awk -v st="AS $1\$" '$0 ~ "^FROM .* " st {p=1; next} /^FROM /{p=0} p && $0 ~ pat {f=1} END{exit !f}' pat="$2" "$DF"; }
stage_has agentbox-claude 'DISABLE_UPDATES=1' && ok "claude self-update is disabled in the claude stage" || bad "claude self-update is disabled in the claude stage" "missing"
stage_has agentbox 'DISABLE_UPDATES=1' || stage_has agentbox-pi 'DISABLE_UPDATES=1' \
	&& bad "DISABLE_UPDATES stays out of the base and pi stages" "found outside the claude stage" \
	|| ok "DISABLE_UPDATES stays out of the base and pi stages"
grep -qE 'MISE_IGNORED_CONFIG_PATHS=[^ ]*/workspace' "$DF" && ok "mise configs under the workspace are ignored at runtime" || bad "mise configs under the workspace are ignored at runtime" "MISE_IGNORED_CONFIG_PATHS is absent"
grep -qE 'MISE_IGNORED_CONFIG_PATHS=[^ ]*/state' "$DF" && bad "the ignore list excludes /state" "ignoring HOME would drop the system config too" || ok "the ignore list excludes /state"
grep -q 'MISE_GLOBAL_CONFIG_FILE=/etc/mise/config.toml' "$DF" && ok "the global mise config points back at /etc/mise" || bad "the global mise config points back at /etc/mise" "missing"
grep -qE 'MISE_(DATA|CONFIG|CACHE)_DIR=/mise|MISE_INSTALL_PATH=' "$DF" && bad "the single-directory /mise mode is not mixed in" "conflicting variables found" || ok "the single-directory /mise mode is not mixed in"
grep -q 'MISE_LOCKED=' "$DF" && bad "locked mode is declared in mise.toml, not inlined as MISE_LOCKED" "still inlined" || ok "locked mode is declared in mise.toml, not inlined as MISE_LOCKED"
# agent stages run mise with HOME=/state inherited; each must point HOME back to /root while installing
for st in agentbox-claude agentbox-pi; do
	stage_has "$st" 'mise install --system' && stage_has "$st" 'HOME=/root' \
		&& ok "the ${st} stage inlines HOME=/root before installing" \
		|| bad "the ${st} stage inlines HOME=/root before installing" "missing"
done
hp="$(grep -oE 'HELM_PLUGINS=[^ \\]+' "$DF" | head -1 | cut -d= -f2)"
case "${hp:-}" in /opt/*) ok "HELM_PLUGINS lives inside the image (${hp})" ;; *) bad "HELM_PLUGINS lives inside the image" "currently ${hp:-unset}" ;; esac
grep -E '^[^#]*go env -w' "$DF" | grep -q . && bad "GOPROXY is not written with go env -w" "the state volume would override it at runtime" || ok "GOPROXY is not written with go env -w"
# A hosted repository builds into its own bin/ (make build) and its skills call the binary by name;
# /workspace/bin is on PATH for that, after the image tools so a committed binary cannot shadow them.
grep -qE '^ *PATH=[^ ]*/bin:/workspace/bin( |\\|$)' "$DF" && ok "PATH ends with /workspace/bin after the image tools" || bad "PATH ends with /workspace/bin after the image tools" "$(grep -E '^ *PATH=' "$DF")"
grep -E 'install -d -o \$\{AGENT_UID\}' "$DF" | grep -q '/agent' && ok "/agent is owned by the agent user (cc-connect lock file)" || bad "/agent is owned by the agent user (cc-connect lock file)" "missing"
grep -q '^USER ' "$DF" && ok "the Dockerfile declares a non-root USER" || bad "the Dockerfile declares a non-root USER" "missing"
case "$(grep -m1 '^FROM ' "$DF")" in "FROM debian:"*) ok "the base image is debian slim" ;; *) bad "the base image is debian slim" "$(grep -m1 '^FROM ' "$DF")" ;; esac
for st in toolchain agentbox agentbox-claude agentbox-pi; do
	grep -qE "^FROM .* AS ${st}\$" "$DF" && ok "stage ${st} exists" || bad "stage ${st} exists" "missing"
done
grep -E 'useradd|groupadd' "$DF" | grep -q '|| true' && bad "useradd/groupadd do not swallow errors" "found || true" || ok "useradd/groupadd do not swallow errors"

# .dockerignore is an allowlist: only files the Dockerfile COPYs enter the build context
head -1 "$ROOT/.dockerignore" | grep -q '^# ' && sed -n '2p' "$ROOT/.dockerignore" | grep -qx '\*' && ok ".dockerignore is an allowlist (first rule is *)" || bad ".dockerignore is an allowlist (first rule is *)" "see the file"
for f in Dockerfile entrypoint.sh etc/ mise.toml mise.lock mise.claude.toml mise.claude.lock mise.pi.toml mise.pi.lock; do
	grep -qx "!$f" "$ROOT/.dockerignore" && ok ".dockerignore allows $f" || bad ".dockerignore allows $f" "missing"
done

# the image carries exactly one script
grep -q '^ENTRYPOINT \["/entrypoint.sh"\]' "$DF" && ok 'ENTRYPOINT is /entrypoint.sh' || bad 'ENTRYPOINT is /entrypoint.sh' "missing"
grep -E '^COPY .*scripts/' "$DF" | grep -q . && bad "the Dockerfile no longer COPYs anything under scripts/" "see the lines above" || ok "the Dockerfile no longer COPYs anything under scripts/"

# builds always go upstream; no mirror branches, proxies only via docker build args
if grep -nE 'MIRROR_PROFILE|MISE_NODE_MIRROR_URL|MISE_GO_DOWNLOAD_MIRROR|MISE_URL_REPLACEMENTS|mirrors\.aliyun\.com|type=secret' "$DF" | grep -q .; then
	bad "no China-mirror branch at build time" "see the lines above"
else
	ok "no China-mirror branch at build time"
fi

# tool versions only from the lock; a literal tool@x.y in the Dockerfile breaks on the next bump
grep -nE '@[0-9]+\.[0-9]+' "$DF" | grep -v '^[0-9]*:#' | grep -q . && bad "the Dockerfile pins no tool versions" "versions must come from the lock" || ok "the Dockerfile pins no tool versions"
grep -nE 'grep -Fq "(v[0-9]+\.[0-9]+\.[0-9]+|go1\.[0-9]+)' "$ROOT/scripts/smoke.sh" | grep -q . && bad "smoke.sh expected versions come from the lock" "a hardcoded version number was found" || ok "smoke.sh expected versions come from the lock"
# smoke keeps no second tool list; it loops over the lock
grep -c 'check_version "' "$ROOT/scripts/smoke.sh" | awk '{exit !($1 <= 6)}' && ok "smoke.sh version-checks only the runtime-critical shims (the rest loop over the lock)" || bad "smoke.sh version-checks only the runtime-critical shims (the rest loop over the lock)" "too many check_version lines"
# containers write into the smoke temp dirs as uid 1000; a host user with another uid (GitHub's
# runner is 1001) cannot rm -rf those entries, so every cleanup must go through scrub_dir
grep -nE '^[^#]*rm -rf' "$ROOT/scripts/smoke.sh" | grep -q . && bad "smoke.sh removes container-written temp dirs only via scrub_dir" "a plain rm -rf was found" || ok "smoke.sh removes container-written temp dirs only via scrub_dir"

# runtime profile: one cn.env file copied into the image, no global file
CN_ENV="$ROOT/etc/agentbox/profiles/cn.env"
[ -f "$CN_ENV" ] && ok "etc/agentbox/profiles/cn.env exists" || bad "etc/agentbox/profiles/cn.env exists" "missing"
[ ! -e "$ROOT/etc/agentbox/profiles/global.env" ] && ok "no global.env (upstream defaults are not written to a file)" || bad "no global.env (upstream defaults are not written to a file)" "still present"
grep -q '^COPY etc/ /etc/' "$DF" && ok "the Dockerfile COPYs etc/ into the image" || bad "the Dockerfile COPYs etc/ into the image" "missing"
grep -q '> /etc/agentbox/profiles/' "$DF" && bad "the Dockerfile no longer inlines profile content" "a statement writing a profile was found" || ok "the Dockerfile no longer inlines profile content"
if grep -vE '^(#|$|[A-Za-z_][A-Za-z0-9_]*=[^ ]+$)' "$CN_ENV" | grep -q .; then
	bad "every cn.env line is a comment / blank / KEY=value" "$(grep -vE '^(#|$|[A-Za-z_][A-Za-z0-9_]*=[^ ]+$)' "$CN_ENV" | head -3)"
else
	ok "every cn.env line is a comment / blank / KEY=value"
fi

# version: git tag -> build arg -> /etc/agentbox/version
[ ! -e "$ROOT/VERSION" ] && ok "no VERSION file (the version comes from a git tag)" || bad "no VERSION file (the version comes from a git tag)" "still present"
grep -q 'AGENTBOX_VERSION' "$DF" && grep -q '/etc/agentbox/version' "$DF" && ok "the Dockerfile writes the build arg into /etc/agentbox/version" || bad "the Dockerfile writes the build arg into /etc/agentbox/version" "missing"
grep -q '/etc/agentbox/version' "$ENTRY" && ok "entrypoint --version reads the in-image version file" || bad "entrypoint --version reads the in-image version file" "missing"
grep -nE '^VERSION="[0-9]' "$ENTRY" "$ROOT"/scripts/*.sh 2>/dev/null | grep -q . && bad "no hardcoded version constants in the scripts" "see the lines above" || ok "no hardcoded version constants in the scripts"

# cache volume is per trust domain; docs must not describe it as shared across instances.
# The pattern below is Chinese on purpose: it matches the (Chinese) docs, not this script's own
# output. Translating it would make this assertion match nothing and pass forever.
grep -rn '跨实例共享' "$ROOT/README.md" "$ROOT"/docs/*.md "$ROOT/docker-compose.yaml" "$ROOT"/examples "$ENTRY" 2>/dev/null | grep -q . \
	&& bad "cache is no longer described as shared across instances" "see the lines above" || ok "cache is no longer described as shared across instances"

# ---------- instance compose files ----------
# One structural check for every docker-compose.yaml the repo generates (new-instance and
# import-instance), against the template they are both cut from: the service is renamed and
# inherits the shared anchor, paths are relative to the instance directory, the shared block the
# deploy skill enforces is intact, and no template hint comment survives into a generated file.
# $1 label, $2 file, $3 service name
check_instance_compose() {
	local label="$1" f="$2" n="$3"
	[ -f "$f" ] && grep -q '^x-agentbox: &agentbox$' "$f" && grep -q "^  ${n}:\$" "$f" && grep -q '^    <<: \*agentbox$' "$f" \
		&& grep -q "^    container_name: agentbox-${n}\$" "$f" && grep -q '^  env_file: \[./env\]$' "$f" \
		&& grep -q '^      - ./config.toml:/agent/config.toml:ro$' "$f" && grep -q "/${n}:/workspace\$" "$f" \
		&& grep -q '^      - state:/state$' "$f" && grep -q '^      - cache:/cache$' "$f" \
		&& grep -q '^  state:$' "$f" && grep -q '^  cache:$' "$f" && grep -q '^    external: true$' "$f" \
		&& grep -q 'cap_drop: \[ALL\]' "$f" && grep -q 'no-new-privileges:true' "$f" && grep -q 'pids: 512' "$f" \
		&& grep -q '^  environment: {AGENTBOX_PROFILE: "${AGENTBOX_PROFILE:-global}", TZ: "${TZ:-UTC}"}$' "$f" \
		&& grep -q '^  healthcheck: {test: \["CMD", "curl", "-sf", "--unix-socket", "/state/.cc-connect/run/api.sock", "http://localhost/sessions"\]' "$f" \
		&& ! grep -q '^      #' "$f" && ! grep -q 'demo' "$f" \
		&& ok "${label} docker-compose.yaml has the shared instance structure" || bad "${label} docker-compose.yaml has the shared instance structure" "$(cat "$f" 2>/dev/null)"
}

# ---------- new-instance skill scaffold ----------
# The skill's scaffold copies examples/demo; these guard the copy against template drift and
# make sure the skill can never produce a non-placeholder value or clobber an existing instance.
group "new-instance scaffold"
SCAFFOLD="$ROOT/.claude/skills/new-instance/scripts/scaffold.sh"
sc="$TMP/scaffold"; mkdir -p "$sc/examples" "$sc/.claude/skills/deploy/references" "$sc/deploy-repo"
cp -R "$ROOT/examples/demo" "$sc/examples/"
cp "$ROOT/.claude/skills/deploy/references/host.env.example" "$ROOT/.claude/skills/deploy/references/defaults.env.example" "$sc/.claude/skills/deploy/references/"
inst="$sc/deploy-repo/hosts/default/instances/data"
if out="$(bash "$SCAFFOLD" --root "$sc" --agent pi data 2>"$sc/err")"; then
	ok "scaffold exits 0 for a fresh name"
else
	bad "scaffold exits 0 for a fresh name" "$(cat "$sc/err")"
fi
[ -z "$out" ] && ok "scaffold prints nothing on stdout (the files are the product)" || bad "scaffold prints nothing on stdout (the files are the product)" "$out"
[ -f "$inst/docker-compose.yaml" ] && [ -f "$inst/config.toml" ] && [ -f "$inst/env" ] && [ ! -e "$inst/env.example" ] \
	&& ok "scaffold writes the instance into deploy-repo/hosts/default/instances/<name> with env, not env.example" \
	|| bad "scaffold writes the instance into deploy-repo/hosts/default/instances/<name> with env, not env.example" "$(ls -A "$inst" 2>/dev/null)"
[ "$(fmode "$inst/env")" = "600" ] \
	&& ok "scaffolded env is 0600" || bad "scaffolded env is 0600" "$(ls -l "$inst/env")"
[ -f "$sc/deploy-repo/hosts/default/host.env" ] && [ -f "$sc/deploy-repo/defaults.env" ] \
	&& ok "scaffold lays out host.env and defaults.env when the repo lacks them" || bad "scaffold lays out host.env and defaults.env when the repo lacks them" "$(find "$sc/deploy-repo" -maxdepth 3)"
grep -vE '^(#|$)' "$sc/deploy-repo/hosts/default/host.env" "$sc/deploy-repo/defaults.env" | grep -vE '=(root@)?(xxx\.xxx\.xxx\.xxx(\.sslip\.io)?|~/\.ssh/xxxx\.pem|127\.0\.0\.1:7890|/data/agentbox|x\.x\.x|global|UTC)$' | grep -q . \
	&& bad "generated host.env and defaults.env hold placeholders only" "$(grep -vE '^(#|$)' "$sc/deploy-repo/hosts/default/host.env" "$sc/deploy-repo/defaults.env")" \
	|| ok "generated host.env and defaults.env hold placeholders only"
grep -q 'host.env' "$sc/err" && grep -q 'defaults.env' "$sc/err" && grep -q 'instances/data/env' "$sc/err" \
	&& ok "scaffold tells the user which files need values" || bad "scaffold tells the user which files need values" "$(cat "$sc/err")"
python3 -c 'import sys,tomllib; c=tomllib.load(open(sys.argv[1],"rb")); p=c["projects"][0]; assert p["name"]=="data" and p["agent"]["type"]=="pi" and "KUBECONFIG" not in p["agent"]["options"]["env"]' "$inst/config.toml" 2>/dev/null \
	&& ok "scaffolded config.toml parses with name and agent type applied and no path variable" \
	|| bad "scaffolded config.toml parses with name and agent type applied and no path variable" "see $inst/config.toml"
grep -q '^PI_KEY=x' "$inst/env" \
	&& ok "pi scaffold uncomments PI_KEY with a placeholder" || bad "pi scaffold uncomments PI_KEY with a placeholder" ""
# real TOML parse so commented-out template blocks do not count, same as the entrypoint does
want="$(python3 -c 'import re,sys,tomllib
def walk(n):
    if isinstance(n,str): yield n
    elif isinstance(n,dict):
        for v in n.values(): yield from walk(v)
    elif isinstance(n,list):
        for v in n: yield from walk(v)
names=set()
for v in walk(tomllib.load(open(sys.argv[1],"rb"))): names.update(re.findall(r"\$\{([A-Z_]+)\}",v))
names.discard("WORK_DIR")
print("\n".join(sorted(names)))' "$inst/config.toml")"
have="$(grep -oE '^[A-Z_]+=' "$inst/env" | tr -d = | sort -u)"
[ -z "$(comm -23 <(echo "$want") <(echo "$have"))" ] \
	&& ok "every placeholder in the scaffolded config has a line in env" \
	|| bad "every placeholder in the scaffolded config has a line in env" "$(comm -23 <(echo "$want") <(echo "$have") | tr '\n' ' ')"
grep -vE '^(#|$)' "$inst/env" | grep -vE '=(cli_|ou_|sk-)?x+$|=https://[a-z.-]+\.example\.com$' | grep -q . \
	&& bad "scaffolded env holds placeholders only" "$(grep -vE '^(#|$)' "$inst/env" | grep -vE '=(cli_|ou_|sk-)?x+$|example\.com')" \
	|| ok "scaffolded env holds placeholders only"
scf="$inst/docker-compose.yaml"
grep -q 'image: ghcr.io/chinayin/agentbox:${AGENTBOX_VERSION}-pi$' "$scf" \
	&& ok "pi scaffold switches the anchor image to the -pi tag" || bad "pi scaffold switches the anchor image to the -pi tag" "$(grep image: "$scf")"
# File credentials travel through the home layer only (docs/CREDENTIALS.md section 2): the scaffolded
# compose carries ./home:/agent/home:ro and no per-file /agent/<file> mount, and --mount is gone.
grep -q '^      - ./home:/agent/home:ro$' "$scf" && [ "$(grep -c '/agent/' "$scf")" -eq 2 ] \
	&& ok "scaffold mounts the home layer and nothing else under /agent besides config.toml" \
	|| bad "scaffold mounts the home layer and nothing else under /agent besides config.toml" "$(grep '/agent/' "$scf")"
check_instance_compose "new-instance" "$scf" data
[ ! -d "$sc/runtime" ] && ok "scaffold creates no local workspace (deploy owns it on the server)" || bad "scaffold creates no local workspace (deploy owns it on the server)" ""
[ ! -e "$sc/examples/data" ] && ok "scaffold writes nothing under examples/" || bad "scaffold writes nothing under examples/" ""
bash "$SCAFFOLD" --root "$sc" data >/dev/null 2>&1; rc=$?
[ "$rc" -eq 1 ] && ok "scaffold refuses to overwrite an existing instance (exit 1)" || bad "scaffold refuses to overwrite an existing instance (exit 1)" "rc=$rc"
before="$(cat "$sc/deploy-repo/hosts/default/host.env")"
bash "$SCAFFOLD" --root "$sc" second >/dev/null 2>&1
[ "$before" = "$(cat "$sc/deploy-repo/hosts/default/host.env")" ] && ok "scaffold never rewrites an existing host.env" || bad "scaffold never rewrites an existing host.env" ""
bash "$SCAFFOLD" --root "$sc" --host hk data >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ] && [ -f "$sc/deploy-repo/hosts/hk/instances/data/env" ] && [ -f "$sc/deploy-repo/hosts/hk/host.env" ] \
	&& ok "--host selects the host directory and lays out its host.env" || bad "--host selects the host directory and lays out its host.env" "rc=$rc"
mkdir -p "$sc/elsewhere"; bash "$SCAFFOLD" --root "$sc" --repo "$sc/elsewhere" other >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ] && [ -f "$sc/elsewhere/hosts/default/instances/other/env" ] \
	&& ok "--repo overrides the default deploy repo for scaffold" || bad "--repo overrides the default deploy repo for scaffold" "rc=$rc"
mv "$sc/deploy-repo" "$sc/deploy-repo.off"
out="$(env -u AGENTBOX_DEPLOY_REPO bash "$SCAFFOLD" --root "$sc" nowhere 2>&1)"; rc=$?
[ "$rc" -eq 2 ] && grep -q 'deploy-repo' <<<"$out" && ok "scaffold without a deploy repo exits 2 and names deploy-repo" || bad "scaffold without a deploy repo exits 2 and names deploy-repo" "rc=$rc $out"
mv "$sc/deploy-repo.off" "$sc/deploy-repo"
bash "$SCAFFOLD" --root "$sc" --mount kubeconfig gone >/dev/null 2>&1; rc=$?
[ "$rc" -eq 1 ] && [ ! -e "$sc/deploy-repo/hosts/default/instances/gone" ] && ok "scaffold rejects the retired --mount flag (exit 1)" || bad "scaffold rejects the retired --mount flag (exit 1)" "rc=$rc"
bash "$SCAFFOLD" --root "$sc" Bad_Name >/dev/null 2>&1; rc=$?
[ "$rc" -eq 1 ] && ok "scaffold rejects an invalid name (exit 1)" || bad "scaffold rejects an invalid name (exit 1)" "rc=$rc"
bash "$SCAFFOLD" --root "$sc" --host Bad_Host x >/dev/null 2>&1; rc=$?
[ "$rc" -eq 1 ] && ok "scaffold rejects an invalid host name (exit 1)" || bad "scaffold rejects an invalid host name (exit 1)" "rc=$rc"
bash "$SCAFFOLD" --root "$sc" demo >/dev/null 2>&1; rc=$?
[ "$rc" -eq 1 ] && ok "scaffold refuses to target the demo template" || bad "scaffold refuses to target the demo template" "rc=$rc"

# ---------- remote-build skill ----------
# The skill's .env supplies defaults; flags and environment must still win, and without any source
# the script must stop with a usage error instead of dialing an empty host.
group "remote-build skill"
RB_SRC="$ROOT/.claude/skills/remote-build/scripts/remote-build.sh"
rb="$TMP/rb"; mkdir -p "$rb/skill/scripts" "$rb/repo"; cp "$RB_SRC" "$rb/skill/scripts/"
printf 'AGENTBOX_REMOTE=user@build.example.test\nAGENTBOX_REMOTE_KEY=~/nope.pem\n' > "$rb/skill/.env"
bash "$rb/skill/scripts/remote-build.sh" --help >/dev/null 2>&1 && ok "remote-build --help exits 0" || bad "remote-build --help exits 0" ""
out="$(env -u AGENTBOX_REMOTE bash "$rb/skill/scripts/remote-build.sh" --dry-run build 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && grep -q 'user@build.example.test' <<<"$out" \
	&& ok "remote-build reads the host from the skill .env" || bad "remote-build reads the host from the skill .env" "rc=$rc $out"
out="$(AGENTBOX_REMOTE=other@env.example.test bash "$rb/skill/scripts/remote-build.sh" --dry-run build 2>&1)"
grep -q 'other@env.example.test' <<<"$out" && ! grep -q 'build.example.test' <<<"$out" \
	&& ok "environment overrides the skill .env" || bad "environment overrides the skill .env" "$out"
out="$(bash "$rb/skill/scripts/remote-build.sh" --remote flag@flag.example.test --dry-run build 2>&1)"
grep -q 'flag@flag.example.test' <<<"$out" && ok "flag overrides the skill .env" || bad "flag overrides the skill .env" "$out"
rm "$rb/skill/.env"
env -u AGENTBOX_REMOTE bash "$rb/skill/scripts/remote-build.sh" --dry-run build >/dev/null 2>&1; rc=$?
[ "$rc" -eq 1 ] && ok "remote-build without any host source exits 1" || bad "remote-build without any host source exits 1" "rc=$rc"
# loopback is the documented SOCKS example and is not topology; anything else that looks like an ip is
[ -f "$ROOT/.claude/skills/remote-build/.env.example" ] && ! grep -v '127\.0\.0\.1' "$ROOT/.claude/skills/remote-build/.env.example" | grep -qE '[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}' \
	&& ok "remote-build .env.example carries no real address" || bad "remote-build .env.example carries no real address" ""
grep -qxF '.claude/skills/*/.env' "$ROOT/.gitignore" && ok "skill .env files are gitignored" || bad "skill .env files are gitignored" ""
grep -qxF '/deploy-repo' "$ROOT/.gitignore" && ok "deploy-repo/ is gitignored" || bad "deploy-repo/ is gitignored" ""
grep -q 'deploy-repo' "$ROOT/README.md" && ok "README names deploy-repo/ as the deploy repo location" || bad "README names deploy-repo/ as the deploy repo location" ""

# ---------- deploy skill ----------
# Same three-level override as remote-build: the skill .env only fills what is still unset, so the
# environment and flags always win, and with no source at all the script must stop instead of
# operating on an empty path.
group "deploy skill"
dp="$TMP/dp"; dps="$dp/root/.claude/skills/deploy"; mkdir -p "$dps/scripts"; cp "$DP_SRC" "$dps/scripts/"
mkdir -p "$dp/repo/hosts/h1/instances/a1" "$dp/other/hosts/h2/instances/a2"
ln -s "$dp/repo" "$dp/root/deploy-repo"
# Every instance is its own compose project; the fixture files carry the shared block the deploy
# skill enforces (cap_drop, no-new-privileges, pids, external network, version, profile and TZ variables).
compose_fixture() {
	cat > "$1" <<'YML'
x-agentbox: &agentbox
  image: ghcr.io/owner/agentbox:${AGENTBOX_VERSION}
  security_opt: [no-new-privileges:true]
  cap_drop: [ALL]
  deploy: {resources: {limits: {pids: 512}}}
  networks: [agentbox]
  env_file: [./env]
  environment: {AGENTBOX_PROFILE: "${AGENTBOX_PROFILE:-global}", TZ: "${TZ:-UTC}"}
  healthcheck: {test: ["CMD", "curl", "-sf", "--unix-socket", "/state/.cc-connect/run/api.sock", "http://localhost/sessions"], interval: 30s}
services:
  svc:
    <<: *agentbox
    volumes: [./config.toml:/agent/config.toml:ro, state:/state]
volumes:
  state:
networks:
  agentbox:
    external: true
YML
}
compose_fixture "$dp/repo/hosts/h1/instances/a1/docker-compose.yaml"
compose_fixture "$dp/other/hosts/h2/instances/a2/docker-compose.yaml"
printf 'DEPLOY_HOST=user@h1.example.test\nDEPLOY_DIR=/data/agentbox\nAGENTBOX_VERSION=0.1.0\n' > "$dp/repo/hosts/h1/host.env"
printf 'DEPLOY_HOST=user@h2.example.test\nDEPLOY_DIR=/data/agentbox\nAGENTBOX_VERSION=0.1.0\n' > "$dp/other/hosts/h2/host.env"
# Every host needs a complete, valid instance once check_all_instances validates locally: config.toml
# plus an env that supplies every placeholder the config references (WORK_DIR excepted; compose
# supplies it, not the env file).
cat > "$dp/repo/hosts/h1/instances/a1/config.toml" <<'TOML'
[[projects]]
name = "a1"
[projects.agent]
type = "claudecode"
[projects.agent.options]
work_dir = "${WORK_DIR}"
[projects.agent.options.env]
ANTHROPIC_AUTH_TOKEN = "${ANTHROPIC_AUTH_TOKEN}"
[[projects.platforms]]
type = "feishu"
[projects.platforms.options]
app_id = "${FEISHU_APP_ID}"
app_secret = "${FEISHU_APP_SECRET}"
TOML
printf 'ANTHROPIC_AUTH_TOKEN=sk-x\nFEISHU_APP_ID=cli_x\nFEISHU_APP_SECRET=x\n' > "$dp/repo/hosts/h1/instances/a1/env"
cat > "$dp/other/hosts/h2/instances/a2/config.toml" <<'TOML'
[[projects]]
name = "a2"
[projects.agent]
type = "claudecode"
[projects.agent.options]
work_dir = "/workspace"
TOML
: > "$dp/other/hosts/h2/instances/a2/env"
bash "$dps/scripts/deploy.sh" --help >/dev/null 2>&1 \
	&& ok "deploy --help exits 0" || bad "deploy --help exits 0" ""
out="$(env -u AGENTBOX_DEPLOY_REPO bash "$dps/scripts/deploy.sh" --dry-run plan h1 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && grep -q "$dp/root/deploy-repo" <<<"$out" \
	&& ok "deploy defaults to <root>/deploy-repo" || bad "deploy defaults to <root>/deploy-repo" "rc=$rc $out"
out="$(AGENTBOX_DEPLOY_REPO="$dp/other" bash "$dps/scripts/deploy.sh" --dry-run plan h2 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && grep -q "$dp/other" <<<"$out" && ! grep -q "deploy-repo" <<<"$out" \
	&& ok "environment overrides the default deploy repo" || bad "environment overrides the default deploy repo" "rc=$rc $out"
out="$(bash "$dps/scripts/deploy.sh" --repo "$dp/other" --dry-run plan h2 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && grep -q "$dp/other" <<<"$out" \
	&& ok "flag overrides the default deploy repo" || bad "flag overrides the default deploy repo" "rc=$rc $out"
rm "$dp/root/deploy-repo"
out="$(env -u AGENTBOX_DEPLOY_REPO bash "$dps/scripts/deploy.sh" plan h1 2>&1)"; rc=$?
[ "$rc" -eq 2 ] && grep -q 'deploy-repo' <<<"$out" \
	&& ok "deploy without any repo source exits 2 and names deploy-repo" || bad "deploy without any repo source exits 2 and names deploy-repo" "rc=$rc $out"
ln -s "$dp/repo" "$dp/root/deploy-repo"
[ ! -e "$ROOT/.claude/skills/deploy/.env.example" ] && ok "deploy skill has no .env.example (repo path is the deploy-repo directory)" || bad "deploy skill has no .env.example (repo path is the deploy-repo directory)" ""
for f in host.env.example defaults.env.example; do
	[ -f "$ROOT/.claude/skills/deploy/references/$f" ] && ! grep -v '127\.0\.0\.1' "$ROOT/.claude/skills/deploy/references/$f" | grep -qE '[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}' \
		&& ok "deploy references/$f carries no real address" || bad "deploy references/$f carries no real address" ""
done
env -u AGENTBOX_DEPLOY_REPO bash "$dps/scripts/deploy.sh" --dry-run plan nosuchhost >/dev/null 2>&1; rc=$?
[ "$rc" -eq 1 ] && ok "deploy rejects an unknown host (exit 1)" || bad "deploy rejects an unknown host (exit 1)" "rc=$rc"
printf 'DEPLOY_DIR=/data/agentbox\n' > "$dp/repo/hosts/h1/host.env"
env -u AGENTBOX_DEPLOY_REPO bash "$dps/scripts/deploy.sh" --dry-run plan h1 >/dev/null 2>&1; rc=$?
[ "$rc" -eq 1 ] && ok "deploy rejects a host.env without DEPLOY_HOST (exit 1)" || bad "deploy rejects a host.env without DEPLOY_HOST (exit 1)" "rc=$rc"
printf 'DEPLOY_HOST=user@h1.example.test\nDEPLOY_DIR=/data/agentbox\nAGENTBOX_VERSION=0.1.0\n' > "$dp/repo/hosts/h1/host.env"
out="$(env -u AGENTBOX_DEPLOY_REPO bash "$dps/scripts/deploy.sh" --dry-run plan h1 2>&1)"
grep -q 'user@h1.example.test' <<<"$out" && grep -q '0.1.0' <<<"$out" \
	&& ok "deploy reads host and version from host.env" || bad "deploy reads host and version from host.env" "$out"
# a1's config.toml (set up above) references ANTHROPIC_AUTH_TOKEN, FEISHU_APP_ID, FEISHU_APP_SECRET;
# drop the last one from env and confirm plan fails locally, naming it, before ever touching a network.
printf 'ANTHROPIC_AUTH_TOKEN=sk-x\nFEISHU_APP_ID=cli_x\n' > "$dp/repo/hosts/h1/instances/a1/env"
out="$(env -u AGENTBOX_DEPLOY_REPO bash "$dps/scripts/deploy.sh" --dry-run plan h1 2>&1)"; rc=$?
[ "$rc" -eq 1 ] && grep -q 'FEISHU_APP_SECRET' <<<"$out" \
	&& ok "deploy names the missing placeholder and exits 1" || bad "deploy names the missing placeholder and exits 1" "rc=$rc $out"
printf 'ANTHROPIC_AUTH_TOKEN=sk-x\nFEISHU_APP_ID=cli_x\nFEISHU_APP_SECRET=x\n' > "$dp/repo/hosts/h1/instances/a1/env"
out="$(env -u AGENTBOX_DEPLOY_REPO bash "$dps/scripts/deploy.sh" --dry-run plan h1 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "deploy plan passes once every placeholder has a value" || bad "deploy plan passes once every placeholder has a value" "rc=$rc $out"
# A dirty deploy repo cannot be traced to a commit; plan/deploy must refuse unless --force says
# otherwise. Make the fixture a real git repo here, so this and every later assertion in this
# group runs against git-tracked state.
( cd "$dp/repo" && git init -q && git add -A && git -c user.email=t@e.test -c user.name=t commit -qm init ) 2>/dev/null
out="$(env -u AGENTBOX_DEPLOY_REPO bash "$dps/scripts/deploy.sh" --dry-run plan h1 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "deploy plan passes on a clean deploy repo" || bad "deploy plan passes on a clean deploy repo" "rc=$rc $out"
printf 'dirty\n' >> "$dp/repo/hosts/h1/instances/a1/env"
env -u AGENTBOX_DEPLOY_REPO bash "$dps/scripts/deploy.sh" --dry-run plan h1 >/dev/null 2>&1; rc=$?
[ "$rc" -eq 1 ] && ok "deploy refuses a dirty deploy repo (exit 1)" || bad "deploy refuses a dirty deploy repo (exit 1)" "rc=$rc"
out="$(env -u AGENTBOX_DEPLOY_REPO bash "$dps/scripts/deploy.sh" --force --dry-run plan h1 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && grep -q 'uncommitted' <<<"$out" \
	&& ok "--force proceeds on a dirty repo and says so" || bad "--force proceeds on a dirty repo and says so" "rc=$rc $out"
( cd "$dp/repo" && git checkout -q -- hosts/h1/instances/a1/env ) 2>/dev/null
out="$(env -u AGENTBOX_DEPLOY_REPO bash "$dps/scripts/deploy.sh" plan h1 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && grep -q 'a1' <<<"$out" && grep -q '0.1.0' <<<"$out" && grep -q 'restart' <<<"$out" \
	&& ok "plan lists the instances, the version and what will restart" || bad "plan lists the instances, the version and what will restart" "rc=$rc $out"
# plan must never dial the host: a bogus proxy would make any connection attempt fail loudly
printf 'DEPLOY_HOST=user@h1.example.test\nDEPLOY_DIR=/data/agentbox\nAGENTBOX_VERSION=0.1.0\nDEPLOY_SOCKS=127.0.0.1:1\n' > "$dp/repo/hosts/h1/host.env"
( cd "$dp/repo" && git add -A && git -c user.email=t@e.test -c user.name=t commit -qm socks ) 2>/dev/null
env -u AGENTBOX_DEPLOY_REPO bash "$dps/scripts/deploy.sh" plan h1 >/dev/null 2>&1; rc=$?
[ "$rc" -eq 0 ] && ok "plan stays offline even with an unusable proxy" || bad "plan stays offline even with an unusable proxy" "rc=$rc"
# DEPLOY_KEY and DEPLOY_SOCKS must be present here so the "connection fields never reach the remote
# .env" assertion below actually exercises those two patterns, not just DEPLOY_HOST=.
printf 'DEPLOY_HOST=user@h1.example.test\nDEPLOY_DIR=/data/agentbox\nAGENTBOX_VERSION=0.1.0\nDEPLOY_KEY=/tmp/nope.pem\nDEPLOY_SOCKS=127.0.0.1:7890\n' > "$dp/repo/hosts/h1/host.env"
( cd "$dp/repo" && git add -A && git -c user.email=t@e.test -c user.name=t commit -qm hostenv ) 2>/dev/null

# The instance compose file is policy: a hand edit that drops the shared block, adds a forbidden
# key, or leaves the version variable out must fail plan locally and name what is wrong. A
# host-level compose file (the pre-2026-09-11 shape) is refused outright rather than ignored.
sed -i.bak -e '/cap_drop/d' -e '/healthcheck/d' "$dp/repo/hosts/h1/instances/a1/docker-compose.yaml"
printf '    privileged: true\n' >> "$dp/repo/hosts/h1/instances/a1/docker-compose.yaml"
out="$(env -u AGENTBOX_DEPLOY_REPO bash "$dps/scripts/deploy.sh" --force --dry-run plan h1 2>&1)"; rc=$?
[ "$rc" -eq 1 ] && grep -q 'missing cap_drop' <<<"$out" && grep -q 'missing healthcheck' <<<"$out" && grep -q 'forbidden privileged' <<<"$out" \
	&& ok "plan refuses an instance compose that drops the shared block (cap_drop, healthcheck) or adds privileged, naming each" \
	|| bad "plan refuses an instance compose that drops the shared block (cap_drop, healthcheck) or adds privileged, naming each" "rc=$rc $out"
mv "$dp/repo/hosts/h1/instances/a1/docker-compose.yaml.bak" "$dp/repo/hosts/h1/instances/a1/docker-compose.yaml"
rm "$dp/repo/hosts/h1/instances/a1/docker-compose.yaml"
out="$(env -u AGENTBOX_DEPLOY_REPO bash "$dps/scripts/deploy.sh" --force --dry-run plan h1 2>&1)"; rc=$?
[ "$rc" -eq 1 ] && grep -q 'docker-compose.yaml' <<<"$out" \
	&& ok "plan refuses an instance without its own docker-compose.yaml" || bad "plan refuses an instance without its own docker-compose.yaml" "rc=$rc $out"
( cd "$dp/repo" && git checkout -q -- hosts/h1/instances/a1/docker-compose.yaml ) 2>/dev/null
printf 'services: {}\n' > "$dp/repo/hosts/h1/docker-compose.yaml"
out="$(env -u AGENTBOX_DEPLOY_REPO bash "$dps/scripts/deploy.sh" --force --dry-run plan h1 2>&1)"; rc=$?
[ "$rc" -eq 1 ] && grep -q 'no longer read' <<<"$out" \
	&& ok "plan refuses a host-level docker-compose.yaml instead of silently ignoring it" || bad "plan refuses a host-level docker-compose.yaml instead of silently ignoring it" "rc=$rc $out"
rm "$dp/repo/hosts/h1/docker-compose.yaml"

# deploy actually pushes config: sync a whitelist, derive each instance's .env, fix permissions,
# then start every instance from its own directory. All of this must show up in --dry-run output
# without ever connecting.
# Image version: --image-version > hosts/<host>/host.env > repo-level defaults.env. A fleet moves
# together from one line; a host that must stay behind pins its own. Each step commits because
# plan refuses a dirty repo.
h1env='DEPLOY_HOST=user@h1.example.test\nDEPLOY_DIR=/data/agentbox\n'
printf 'AGENTBOX_VERSION=9.9.9\n' > "$dp/repo/defaults.env"
printf "$h1env" > "$dp/repo/hosts/h1/host.env"
( cd "$dp/repo" && git add -A && git -c user.email=t@e.test -c user.name=t commit -qm defaults ) 2>/dev/null
out="$(env -u AGENTBOX_DEPLOY_REPO bash "$dps/scripts/deploy.sh" --dry-run plan h1 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && grep -q '9.9.9 (from defaults.env)' <<<"$out" \
	&& ok "defaults.env supplies the version when host.env omits it" || bad "defaults.env supplies the version when host.env omits it" "rc=$rc $out"
printf "${h1env}AGENTBOX_VERSION=0.1.0\n" > "$dp/repo/hosts/h1/host.env"
( cd "$dp/repo" && git add -A && git -c user.email=t@e.test -c user.name=t commit -qm pin ) 2>/dev/null
out="$(env -u AGENTBOX_DEPLOY_REPO bash "$dps/scripts/deploy.sh" --dry-run plan h1 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && grep -q '0.1.0 (from hosts/h1/host.env)' <<<"$out" \
	&& ok "host.env pins a single host past the repo default" || bad "host.env pins a single host past the repo default" "rc=$rc $out"
out="$(env -u AGENTBOX_DEPLOY_REPO bash "$dps/scripts/deploy.sh" --image-version 0.2.0 --dry-run plan h1 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && grep -q '0.2.0 (from --image-version)' <<<"$out" \
	&& ok "--image-version wins over both files" || bad "--image-version wins over both files" "rc=$rc $out"
rm "$dp/repo/defaults.env"
printf "$h1env" > "$dp/repo/hosts/h1/host.env"
( cd "$dp/repo" && git add -A && git -c user.email=t@e.test -c user.name=t commit -qm noversion ) 2>/dev/null
out="$(env -u AGENTBOX_DEPLOY_REPO bash "$dps/scripts/deploy.sh" --dry-run plan h1 2>&1)"; rc=$?
[ "$rc" -eq 1 ] && grep -q 'defaults.env' <<<"$out" && grep -q 'host.env' <<<"$out" \
	&& ok "no version anywhere names both files and exits 1" || bad "no version anywhere names both files and exits 1" "rc=$rc $out"
printf "${h1env}AGENTBOX_VERSION=0.1.0\n" > "$dp/repo/hosts/h1/host.env"
( cd "$dp/repo" && git add -A && git -c user.email=t@e.test -c user.name=t commit -qm version ) 2>/dev/null
# Runtime mirror profile: a host fact, so it lives in host.env and is derived into every instance's
# remote .env next to the version (2026-09-21: two instances on a cn host ran with upstream sources
# because nothing in the deploy chain carried AGENTBOX_PROFILE). A typo must fail locally, since the
# entrypoint only warns about an unknown profile.
out="$(env -u AGENTBOX_DEPLOY_REPO bash "$dps/scripts/deploy.sh" --dry-run plan h1 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && grep -q 'profile:   global (from default)' <<<"$out" \
	&& ok "profile defaults to global when host.env omits it" || bad "profile defaults to global when host.env omits it" "rc=$rc $out"
printf "${h1env}AGENTBOX_VERSION=0.1.0\nAGENTBOX_PROFILE=cn\n" > "$dp/repo/hosts/h1/host.env"
( cd "$dp/repo" && git add -A && git -c user.email=t@e.test -c user.name=t commit -qm profile ) 2>/dev/null
out="$(env -u AGENTBOX_DEPLOY_REPO bash "$dps/scripts/deploy.sh" --dry-run deploy h1 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && grep -q 'profile:   cn (from hosts/h1/host.env)' <<<"$out" && grep -q 'AGENTBOX_PROFILE=cn TZ=[A-Za-z/_]* for every instance' <<<"$out" \
	&& ok "host.env AGENTBOX_PROFILE is derived into every instance's remote .env" || bad "host.env AGENTBOX_PROFILE is derived into every instance's remote .env" "rc=$rc $out"
printf "${h1env}AGENTBOX_VERSION=0.1.0\nAGENTBOX_PROFILE=CN\n" > "$dp/repo/hosts/h1/host.env"
out="$(env -u AGENTBOX_DEPLOY_REPO bash "$dps/scripts/deploy.sh" --force --dry-run plan h1 2>&1)"; rc=$?
[ "$rc" -eq 1 ] && grep -q 'AGENTBOX_PROFILE must be cn or global' <<<"$out" \
	&& ok "an unknown profile value fails plan locally (exit 1)" || bad "an unknown profile value fails plan locally (exit 1)" "rc=$rc $out"
sed -i.bak '/AGENTBOX_PROFILE/d' "$dp/repo/hosts/h1/instances/a1/docker-compose.yaml"
printf "${h1env}AGENTBOX_VERSION=0.1.0\n" > "$dp/repo/hosts/h1/host.env"
out="$(env -u AGENTBOX_DEPLOY_REPO bash "$dps/scripts/deploy.sh" --force --dry-run plan h1 2>&1)"; rc=$?
[ "$rc" -eq 1 ] && grep -q 'missing .*AGENTBOX_PROFILE' <<<"$out" \
	&& ok "plan refuses an instance compose that does not pass the profile through" || bad "plan refuses an instance compose that does not pass the profile through" "rc=$rc $out"
mv "$dp/repo/hosts/h1/instances/a1/docker-compose.yaml.bak" "$dp/repo/hosts/h1/instances/a1/docker-compose.yaml"
( cd "$dp/repo" && git add -A && git -c user.email=t@e.test -c user.name=t commit -qm version ) 2>/dev/null
# Time zone, same channel as the profile (2026-09-21: "0 9 * * *" fired at 17:00 Beijing time on a
# UTC container). Default UTC, host.env overrides, a name glibc would silently ignore fails plan.
out="$(env -u AGENTBOX_DEPLOY_REPO bash "$dps/scripts/deploy.sh" --dry-run deploy h1 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && grep -q 'timezone:  UTC (from default)' <<<"$out" && grep -q 'TZ=UTC for every instance' <<<"$out" \
	&& ok "TZ defaults to UTC and is written into every instance's remote .env" || bad "TZ defaults to UTC and is written into every instance's remote .env" "rc=$rc $out"
printf "${h1env}AGENTBOX_VERSION=0.1.0\nTZ=Asia/Shanghai\n" > "$dp/repo/hosts/h1/host.env"
out="$(env -u AGENTBOX_DEPLOY_REPO bash "$dps/scripts/deploy.sh" --force --dry-run deploy h1 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && grep -q 'timezone:  Asia/Shanghai (from hosts/h1/host.env)' <<<"$out" && grep -q 'TZ=Asia/Shanghai for every instance' <<<"$out" \
	&& ok "host.env TZ is derived into the remote .env" || bad "host.env TZ is derived into the remote .env" "rc=$rc $out"
printf "${h1env}AGENTBOX_VERSION=0.1.0\nTZ=Asia/Beijing\n" > "$dp/repo/hosts/h1/host.env"
out="$(env -u AGENTBOX_DEPLOY_REPO bash "$dps/scripts/deploy.sh" --force --dry-run plan h1 2>&1)"; rc=$?
[ "$rc" -eq 1 ] && grep -q 'TZ Asia/Beijing is not in /usr/share/zoneinfo' <<<"$out" \
	&& ok "an unknown zone name fails plan locally (exit 1)" || bad "an unknown zone name fails plan locally (exit 1)" "rc=$rc $out"
printf "${h1env}AGENTBOX_VERSION=0.1.0\nTZ=Asia/Shanghai; rm -rf /\n" > "$dp/repo/hosts/h1/host.env"
out="$(env -u AGENTBOX_DEPLOY_REPO bash "$dps/scripts/deploy.sh" --force --dry-run plan h1 2>&1)"; rc=$?
[ "$rc" -eq 1 ] && grep -q 'TZ must be an IANA zone name' <<<"$out" \
	&& ok "a TZ value with shell metacharacters fails plan locally (exit 1)" || bad "a TZ value with shell metacharacters fails plan locally (exit 1)" "rc=$rc $out"
sed -i.bak 's/, TZ: "${TZ:-UTC}"//' "$dp/repo/hosts/h1/instances/a1/docker-compose.yaml"
printf "${h1env}AGENTBOX_VERSION=0.1.0\n" > "$dp/repo/hosts/h1/host.env"
out="$(env -u AGENTBOX_DEPLOY_REPO bash "$dps/scripts/deploy.sh" --force --dry-run plan h1 2>&1)"; rc=$?
[ "$rc" -eq 1 ] && grep -q 'missing .*TZ' <<<"$out" \
	&& ok "plan refuses an instance compose that does not pass TZ through" || bad "plan refuses an instance compose that does not pass TZ through" "rc=$rc $out"
mv "$dp/repo/hosts/h1/instances/a1/docker-compose.yaml.bak" "$dp/repo/hosts/h1/instances/a1/docker-compose.yaml"
( cd "$dp/repo" && git add -A && git -c user.email=t@e.test -c user.name=t commit -qm tz ) 2>/dev/null
# Network subnet (2026-11-23: docker picked 172.20.0.0/16 for agentbox on a host whose VPC peers
# with a 172.20.0.0/16 VPC, so the host could not reach it). No default: unset keeps docker's own
# choice; host.env pins it; an existing network with another subnet is refused, never recreated.
out="$(env -u AGENTBOX_DEPLOY_REPO bash "$dps/scripts/deploy.sh" --dry-run deploy h1 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && grep -q 'subnet:    docker default' <<<"$out" && grep -q 'docker network create agentbox' <<<"$out" && ! grep -q -- '--subnet' <<<"$out" \
	&& ok "unset subnet keeps the plain create" || bad "unset subnet keeps the plain create" "rc=$rc $out"
printf "${h1env}AGENTBOX_VERSION=0.1.0\nAGENTBOX_SUBNET=198.18.0.0/24\n" > "$dp/repo/hosts/h1/host.env"
out="$(env -u AGENTBOX_DEPLOY_REPO bash "$dps/scripts/deploy.sh" --force --dry-run deploy h1 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && grep -q 'subnet:    198.18.0.0/24 (from hosts/h1/host.env)' <<<"$out" \
	&& grep -q 'docker network create --subnet 198.18.0.0/24 agentbox' <<<"$out" && grep -q 'host.env wants 198.18.0.0/24' <<<"$out" \
	&& ok "host.env subnet is used for create and checked against an existing network" || bad "host.env subnet is used for create and checked against an existing network" "rc=$rc $out"
check_line="$(grep -n 'host.env wants 198.18.0.0/24' <<<"$out" | head -1 | cut -d: -f1)"
sync_line="$(grep -n 'plan: rsync' <<<"$out" | head -1 | cut -d: -f1)"
[ -n "$check_line" ] && [ -n "$sync_line" ] && [ "$check_line" -lt "$sync_line" ] \
	&& ok "the subnet check runs before anything is synced to the server" || bad "the subnet check runs before anything is synced to the server" "check=$check_line sync=$sync_line"
grep -q 'has subnet ${cur}' <<<"$out" \
	&& ok "the existing subnet is read on the server, not expanded locally" || bad "the existing subnet is read on the server, not expanded locally" "$out"
printf "${h1env}AGENTBOX_VERSION=0.1.0\nAGENTBOX_SUBNET=198.18.0.0\n" > "$dp/repo/hosts/h1/host.env"
out="$(env -u AGENTBOX_DEPLOY_REPO bash "$dps/scripts/deploy.sh" --force --dry-run plan h1 2>&1)"; rc=$?
[ "$rc" -eq 1 ] && grep -q 'AGENTBOX_SUBNET must be an IPv4 CIDR' <<<"$out" \
	&& ok "a subnet without a prefix length fails plan locally (exit 1)" || bad "a subnet without a prefix length fails plan locally (exit 1)" "rc=$rc $out"
printf "${h1env}AGENTBOX_VERSION=0.1.0\nAGENTBOX_SUBNET=198.18.0.0/24; rm -rf /\n" > "$dp/repo/hosts/h1/host.env"
out="$(env -u AGENTBOX_DEPLOY_REPO bash "$dps/scripts/deploy.sh" --force --dry-run plan h1 2>&1)"; rc=$?
[ "$rc" -eq 1 ] && grep -q 'AGENTBOX_SUBNET must be an IPv4 CIDR' <<<"$out" \
	&& ok "a subnet with shell metacharacters fails plan locally (exit 1)" || bad "a subnet with shell metacharacters fails plan locally (exit 1)" "rc=$rc $out"
printf "${h1env}AGENTBOX_VERSION=0.1.0\n" > "$dp/repo/hosts/h1/host.env"
printf 'AGENTBOX_SUBNET=198.18.0.0/24\n' > "$dp/repo/defaults.env"
out="$(env -u AGENTBOX_DEPLOY_REPO bash "$dps/scripts/deploy.sh" --force --dry-run deploy h1 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && grep -q 'subnet:    docker default' <<<"$out" \
	&& ok "defaults.env cannot set the subnet" || bad "defaults.env cannot set the subnet" "rc=$rc $out"
rm "$dp/repo/defaults.env"

out="$(env -u AGENTBOX_DEPLOY_REPO bash "$dps/scripts/deploy.sh" --dry-run deploy h1 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "deploy --dry-run exits 0" || bad "deploy --dry-run exits 0" "rc=$rc $out"
grep -q 'rsync' <<<"$out" && grep -q 'docker compose up' <<<"$out" && grep -q 'chmod 600' <<<"$out" \
	&& ok "dry-run shows rsync, compose and the 0600 step" || bad "dry-run shows rsync, compose and the 0600 step" "$out"
# 2026-09-10: plain `compose up -d` left the container running on a config-only change, so the
# first real deploy shipped a config the container never read. config.toml is a bind mount and
# rsync swaps the inode; only a recreate picks it up.
grep -q 'docker compose up -d --force-recreate' <<<"$out" \
	&& ok "compose up recreates containers so a config-only change lands" || bad "compose up recreates containers so a config-only change lands" "$out"
# one compose project per instance: compose runs from inside the instance directory, validates the
# rendered file first, and the derived .env lands in that directory, not at the deploy root
grep -q "cd '/data/agentbox/instances/a1' && docker compose config -q && docker compose pull && docker compose up -d --force-recreate" <<<"$out" \
	&& ok "each instance is deployed from its own directory as its own compose project" || bad "each instance is deployed from its own directory as its own compose project" "$out"
grep -q 'instances/<name>/.env with AGENTBOX_VERSION=0.1.0' <<<"$out" && ! grep -q "write /data/agentbox/.env" <<<"$out" \
	&& ok "the derived .env is written per instance directory" || bad "the derived .env is written per instance directory" "$out"
grep -q 'retire it with remove' <<<"$out" \
	&& ok "deploy refuses to mirror away an instance the server still runs (remove first)" || bad "deploy refuses to mirror away an instance the server still runs (remove first)" "$out"
grep -q 'docker network' <<<"$out" && grep -q 'agentbox' <<<"$out" \
	&& ok "dry-run shows the deploy skill ensuring the agentbox network exists" || bad "dry-run shows the deploy skill ensuring the agentbox network exists" "$out"
grep -q 'chown -R 1000:1000' <<<"$out" && grep -q 'config.toml and claude/ excepted' <<<"$out" \
	&& ok "dry-run shows file credentials tightened and the instance directory chowned" || bad "dry-run shows file credentials tightened and the instance directory chowned" "$out"
# the transport is a whitelist: nothing from the agentbox source tree may appear in the rsync source
grep -q "rsync .* $dp/root/deploy-repo/hosts/h1/instances " <<<"$out" && ! grep -qE 'Dockerfile|entrypoint\.sh|mise\.toml|hosts/h1/docker-compose' <<<"$out" \
	&& ok "rsync source is the instances tree only, no host compose, no agentbox source" || bad "rsync source is the instances tree only, no host compose, no agentbox source" "$out"
grep -q 'AGENTBOX_VERSION=0.1.0' <<<"$out" \
	&& ok "the remote .env is derived, not synced" || bad "the remote .env is derived, not synced" "$out"
! grep -qE 'DEPLOY_KEY|DEPLOY_SOCKS|DEPLOY_HOST=' <<<"$out" \
	&& ok "connection fields never reach the remote .env" || bad "connection fields never reach the remote .env" "$out"
# a1's env carries ANTHROPIC_AUTH_TOKEN=sk-x; even with -v it must never be echoed to the plan output.
vout="$(env -u AGENTBOX_DEPLOY_REPO bash "$dps/scripts/deploy.sh" --dry-run -v deploy h1 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ! grep -q 'sk-x' <<<"$vout" \
	&& ok "instance secrets never appear in dry-run -v output" || bad "instance secrets never appear in dry-run -v output" "rc=$rc $vout"
# The skill manifest is an ordinary instance file: rsynced with the rest, no merging, no repo-level
# default. One instance, one manifest, and nothing inherited to reason about.
printf '{"version":1,"skills":{"alpha":{"source":"owner/one"}}}\n' > "$dp/repo/hosts/h1/instances/a1/skills-lock.json"
( cd "$dp/repo" && git add -A && git -c user.email=t@e.test -c user.name=t commit -qm manifest ) 2>/dev/null
out="$(env -u AGENTBOX_DEPLOY_REPO bash "$dps/scripts/deploy.sh" --dry-run -v deploy h1 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ! grep -qi 'merge' <<<"$out" \
	&& ok "deploy ships the instance manifest without merging anything into it" || bad "deploy ships the instance manifest without merging anything into it" "rc=$rc $out"
rm "$dp/repo/hosts/h1/instances/a1/skills-lock.json"
( cd "$dp/repo" && git add -A && git -c user.email=t@e.test -c user.name=t commit -qm nomanifest ) 2>/dev/null
# workspace-init/ seeds the instance's workspace: files the agent must own and may rewrite (a repo's
# gitignored secrets/), so no :ro mount. It goes straight into the workspace without overwriting, and
# stays out of the instances/ mirror, otherwise the host would hold a second plaintext copy.
! grep -q 'will seed' <<<"$out" && ! grep -q 'ignore-existing' <<<"$out" \
	&& ok "an instance without workspace-init gets no seed step" || bad "an instance without workspace-init gets no seed step" "$out"
mkdir -p "$dp/repo/hosts/h1/instances/a1/workspace-init/secrets"
printf 'TOKEN=sk-init\n' > "$dp/repo/hosts/h1/instances/a1/workspace-init/secrets/x.env"
( cd "$dp/repo" && git add -A && git -c user.email=t@e.test -c user.name=t commit -qm seed ) 2>/dev/null
out="$(env -u AGENTBOX_DEPLOY_REPO bash "$dps/scripts/deploy.sh" --dry-run -v deploy h1 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && grep -q "rsync -a --ignore-existing $dp/root/deploy-repo/hosts/h1/instances/a1/workspace-init/ user@h1.example.test:/data/agentbox/workspaces/a1/" <<<"$out" \
	&& ok "workspace-init is synced into the workspace without overwriting" || bad "workspace-init is synced into the workspace without overwriting" "rc=$rc $out"
grep -q 'chown -R 1000:1000 /data/agentbox/workspaces/a1' <<<"$out" \
	&& ok "the seeded workspace is chowned to the agent uid" || bad "the seeded workspace is chowned to the agent uid" "$out"
grep -qF -- '--delete-excluded --exclude=/instances/*/workspace-init' <<<"$out" \
	&& ok "workspace-init stays out of the instances/ mirror" || bad "workspace-init stays out of the instances/ mirror" "$out"
grep -q 'will seed: workspaces/a1 from instances/a1/workspace-init' <<<"$out" \
	&& ok "plan announces the seed step" || bad "plan announces the seed step" "$out"
! grep -q 'sk-init' <<<"$out" \
	&& ok "workspace-init contents never appear in dry-run -v output" || bad "workspace-init contents never appear in dry-run -v output" "$out"
rm -r "$dp/repo/hosts/h1/instances/a1/workspace-init"
( cd "$dp/repo" && git add -A && git -c user.email=t@e.test -c user.name=t commit -qm noseed ) 2>/dev/null
# workspace/ carries operator-owned files (CLAUDE.md, .claude/agents/). Once --ignore-existing kept a
# rewritten prompt from ever reaching a running instance, so this directory is synced without it, and
# without --delete so the agent's own files next to them survive; it also stays out of the mirror.
! grep -q 'will overwrite' <<<"$out" \
	&& ok "an instance without workspace/ gets no overwrite step" || bad "an instance without workspace/ gets no overwrite step" "$out"
mkdir -p "$dp/repo/hosts/h1/instances/a1/workspace/.claude/agents"
printf '# prompt-v2\n' > "$dp/repo/hosts/h1/instances/a1/workspace/CLAUDE.md"
( cd "$dp/repo" && git add -A && git -c user.email=t@e.test -c user.name=t commit -qm wsdecl ) 2>/dev/null
out="$(env -u AGENTBOX_DEPLOY_REPO bash "$dps/scripts/deploy.sh" --dry-run -v deploy h1 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && grep -q "rsync -a $dp/root/deploy-repo/hosts/h1/instances/a1/workspace/ user@h1.example.test:/data/agentbox/workspaces/a1/" <<<"$out" \
	&& ok "workspace/ is synced into the workspace overwriting existing files" || bad "workspace/ is synced into the workspace overwriting existing files" "rc=$rc $out"
! grep -q 'ignore-existing' <<<"$out" && ! grep -q -- '--delete .*workspace/ ' <<<"$out" \
	&& ok "workspace/ sync uses neither --ignore-existing nor --delete" || bad "workspace/ sync uses neither --ignore-existing nor --delete" "$out"
grep -qF -- '--exclude=/instances/*/workspace ' <<<"$out" \
	&& ok "workspace/ stays out of the instances/ mirror" || bad "workspace/ stays out of the instances/ mirror" "$out"
grep -q 'chown -R 1000:1000 /data/agentbox/workspaces/a1' <<<"$out" \
	&& ok "a workspace fed only by workspace/ is still chowned to the agent uid" || bad "a workspace fed only by workspace/ is still chowned to the agent uid" "$out"
grep -q 'will overwrite: workspaces/a1 from instances/a1/workspace' <<<"$out" \
	&& ok "plan announces the overwrite step" || bad "plan announces the overwrite step" "$out"
rm -r "$dp/repo/hosts/h1/instances/a1/workspace"
( cd "$dp/repo" && git add -A && git -c user.email=t@e.test -c user.name=t commit -qm nowsdecl ) 2>/dev/null

out="$(env -u AGENTBOX_DEPLOY_REPO bash "$dps/scripts/deploy.sh" --dry-run status h1 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && grep -q 'compose ps' <<<"$out" \
	&& ok "status dry-run shows compose ps" || bad "status dry-run shows compose ps" "rc=$rc $out"
# A skill-less agent is healthy in ps; the marker is the only thing that says otherwise.
grep -q '.agentbox-skills-missing' <<<"$out" \
	&& ok "status reads the missing-skills marker out of each container" || bad "status reads the missing-skills marker out of each container" "$out"
out="$(env -u AGENTBOX_DEPLOY_REPO bash "$dps/scripts/deploy.sh" --dry-run status 2>&1)"; rc=$?
[ "$rc" -eq 1 ] && ok "status without a host exits 1" || bad "status without a host exits 1" "rc=$rc"
# remove retires an instance the repo no longer has: refuse while the directory still exists (a
# deploy would bring it back), and never touch volumes.
out="$(env -u AGENTBOX_DEPLOY_REPO bash "$dps/scripts/deploy.sh" --dry-run remove h1 a1 2>&1)"; rc=$?
[ "$rc" -eq 1 ] && grep -q 'still in the deploy repo' <<<"$out" \
	&& ok "remove refuses an instance the repo still has (exit 1)" || bad "remove refuses an instance the repo still has (exit 1)" "rc=$rc $out"
out="$(env -u AGENTBOX_DEPLOY_REPO bash "$dps/scripts/deploy.sh" --dry-run remove h1 gone 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && grep -q "instances/gone' && docker compose down" <<<"$out" && grep -q "rm -rf '/data/agentbox/instances/gone'" <<<"$out" && ! grep -q 'down -v\|volume rm' <<<"$out" \
	&& ok "remove dry-run shows compose down and the directory deletion, volumes untouched" || bad "remove dry-run shows compose down and the directory deletion, volumes untouched" "rc=$rc $out"
env -u AGENTBOX_DEPLOY_REPO bash "$dps/scripts/deploy.sh" --dry-run remove h1 >/dev/null 2>&1; rc=$?
[ "$rc" -eq 1 ] && ok "remove without an instance exits 1" || bad "remove without an instance exits 1" "rc=$rc"

# ---------- import-instance skill ----------
# Reverse of new-instance: reads a running bare-metal cc-connect instance and writes the agentbox
# shape into the deploy repo. Fixture is a fake source instance under mktemp; nothing dials out.
group "import-instance skill"
IM_SRC="$ROOT/.claude/skills/import-instance/scripts"
im="$TMP/im"; mkdir -p "$im/skills/import-instance/scripts" "$im/repo/hosts/h1/instances" "$im/other/hosts/h2/instances"
cp "$IM_SRC"/* "$im/skills/import-instance/scripts/"
# render.py resolves lock files via ROOT, which the driver derives from its own script path
# (SKILL_DIR/../../..); under this fixture's shallower copy that lands on $TMP, not $ROOT. Mirror
# the real lock files there so the driver's tool-coverage step reads the genuine mise*.lock content.
cp "$ROOT/mise.lock" "$ROOT/mise.claude.lock" "$ROOT/mise.pi.lock" "$TMP/"
# The driver also reads the instance compose template from ROOT (examples/demo/docker-compose.yaml).
mkdir -p "$TMP/examples/demo" && cp "$ROOT/examples/demo/docker-compose.yaml" "$TMP/examples/demo/"
printf 'AGENTBOX_IMPORT_SOURCE=user@src.example.test\nAGENTBOX_IMPORT_KEY=~/nope.pem\n' > "$im/skills/import-instance/.env"
# The driver's ROOT is $TMP under this fixture (see above), so the default deploy repo is $TMP/deploy-repo.
ln -s "$im/repo" "$TMP/deploy-repo"
printf 'DEPLOY_HOST=user@h1.example.test\nDEPLOY_DIR=/data/agentbox\nAGENTBOX_VERSION=0.2.0\n' > "$im/repo/hosts/h1/host.env"
printf 'DEPLOY_HOST=user@h2.example.test\nDEPLOY_DIR=/data/agentbox\nAGENTBOX_VERSION=0.2.0\n' > "$im/other/hosts/h2/host.env"
IMPORT="$im/skills/import-instance/scripts/import-instance.sh"
bash "$IMPORT" --help >/dev/null 2>&1 && ok "import-instance --help exits 0" || bad "import-instance --help exits 0" ""
out="$(env -u AGENTBOX_IMPORT_SOURCE -u AGENTBOX_DEPLOY_REPO bash "$IMPORT" --dry-run plan /srv/x 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && grep -q 'user@src.example.test' <<<"$out" && grep -q 'collect.sh' <<<"$out" \
	&& ok "import-instance reads the source host from the skill .env and plans an ssh collect" || bad "import-instance reads the source host from the skill .env and plans an ssh collect" "rc=$rc $out"
out="$(AGENTBOX_IMPORT_SOURCE=other@env.example.test bash "$IMPORT" --dry-run plan /srv/x 2>&1)"
grep -q 'other@env.example.test' <<<"$out" && ! grep -q 'src.example.test' <<<"$out" \
	&& ok "environment overrides the import-instance skill .env" || bad "environment overrides the import-instance skill .env" "$out"
out="$(bash "$IMPORT" --source flag@flag.example.test --dry-run plan /srv/x 2>&1)"
grep -q 'flag@flag.example.test' <<<"$out" && ok "flag overrides the import-instance skill .env" || bad "flag overrides the import-instance skill .env" "$out"
out="$(env -u AGENTBOX_DEPLOY_REPO bash "$IMPORT" --dry-run import --host h1 --name x /srv/x 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && grep -q "$TMP/deploy-repo/hosts/h1/instances/x" <<<"$out" \
	&& ok "import-instance defaults to <root>/deploy-repo" || bad "import-instance defaults to <root>/deploy-repo" "rc=$rc $out"
out="$(AGENTBOX_DEPLOY_REPO="$im/other" bash "$IMPORT" --dry-run import --host h2 --name x /srv/x 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && grep -q "$im/other/hosts/h2" <<<"$out" && ! grep -q "$im/repo" <<<"$out" \
	&& ok "environment overrides the deploy repo path for import-instance" || bad "environment overrides the deploy repo path for import-instance" "rc=$rc $out"
out="$(bash "$IMPORT" --repo "$im/other" --dry-run import --host h2 --name x /srv/x 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && grep -q "$im/other/hosts/h2" <<<"$out" \
	&& ok "--repo overrides the deploy repo path for import-instance" || bad "--repo overrides the deploy repo path for import-instance" "rc=$rc $out"
mv "$im/skills/import-instance/.env" "$im/skills/import-instance/.env.off"
env -u AGENTBOX_IMPORT_SOURCE bash "$IMPORT" --dry-run plan /srv/x >/dev/null 2>&1; rc=$?
[ "$rc" -eq 1 ] && ok "import-instance without any source host exits 1" || bad "import-instance without any source host exits 1" "rc=$rc"
mv "$im/skills/import-instance/.env.off" "$im/skills/import-instance/.env"
rm "$TMP/deploy-repo"
out="$(env -u AGENTBOX_DEPLOY_REPO bash "$IMPORT" --dry-run import --host h1 --name x /srv/x 2>&1)"; rc=$?
[ "$rc" -eq 2 ] && grep -q 'deploy-repo' <<<"$out" \
	&& ok "import without any repo source exits 2 and names deploy-repo" || bad "import without any repo source exits 2 and names deploy-repo" "rc=$rc $out"
ln -s "$im/repo" "$TMP/deploy-repo"
env -u AGENTBOX_DEPLOY_REPO bash "$IMPORT" --dry-run import --host nosuch --name x /srv/x >/dev/null 2>&1; rc=$?
[ "$rc" -eq 2 ] && ok "import-instance rejects a host missing from the deploy repo (exit 2)" || bad "import-instance rejects a host missing from the deploy repo (exit 2)" "rc=$rc"
bash "$IMPORT" --dry-run import --host h1 /srv/x >/dev/null 2>&1; rc=$?
[ "$rc" -eq 1 ] && ok "import without --name exits 1" || bad "import without --name exits 1" "rc=$rc"
bash "$IMPORT" --dry-run import --host h1 --name Bad_Name /srv/x >/dev/null 2>&1; rc=$?
[ "$rc" -eq 1 ] && ok "import rejects an invalid instance name (exit 1)" || bad "import rejects an invalid instance name (exit 1)" "rc=$rc"
bash "$IMPORT" --dry-run frobnicate /srv/x >/dev/null 2>&1; rc=$?
[ "$rc" -eq 1 ] && ok "import-instance rejects an unknown action (exit 1)" || bad "import-instance rejects an unknown action (exit 1)" "rc=$rc"
[ -f "$ROOT/.claude/skills/import-instance/.env.example" ] && ! grep -v '127\.0\.0\.1' "$ROOT/.claude/skills/import-instance/.env.example" | grep -qE '[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}' \
	&& ok "import-instance .env.example carries no real address" || bad "import-instance .env.example carries no real address" ""

# Fake source: an instance dir, an owner home with credentials and user skills, a workspace with
# project skills. Values are fixtures and must never show up in any output of the skill.
src="$im/src/inst"; shome="$im/src/home"; sws="$im/src/ws"
mkdir -p "$src" "$shome/.kube" "$shome/.ssh" "$shome/.claude/skills/alpha" "$shome/.claude/skills/beta" "$shome/.agents" \
	"$shome/.config/systemd/user" "$sws/.claude/skills/gamma" "$sws/skills/delta"
cat > "$src/config.toml" <<TOML
language = "zh"

[log]
level = "info"

[[projects]]
name = "src-ops"
admin_from = "ou_fixture_admin"

[projects.agent]
type = "claudecode"

[projects.agent.options]
work_dir = "$sws" # keep this comment
mode = "bypassPermissions"

[projects.agent.options.env]
ANTHROPIC_BASE_URL = "\${ANTHROPIC_BASE_URL}"
ANTHROPIC_AUTH_TOKEN = "\${ANTHROPIC_AUTH_TOKEN}"
ANTHROPIC_MODEL = "vendor/model-x"
GATEWAY_ADMIN_TOKEN = "sk-fixture-secret-in-config"
EXTRA_API_SECRET = 'fixture-single-quoted'
KUBECONFIG = "$shome/.kube/dev.yaml:$shome/.kube/prod.yaml"
HTTPS_PROXY = "http://proxy.example.test:7890"
NO_PROXY = "localhost,127.0.0.1"
CLAUDE_CODE_MAX_CONTEXT_TOKENS = "999"

[[projects.platforms]]
type = "feishu"

[projects.platforms.options]
app_id = "\${FEISHU_APP_ID}"
app_secret = "\${FEISHU_APP_SECRET}"
allow_from = "ou_fixture_user"
TOML
printf 'FEISHU_APP_ID=cli_fixture\nFEISHU_APP_SECRET=fixture-feishu-secret\nANTHROPIC_BASE_URL=https://gw.example.test\nANTHROPIC_AUTH_TOKEN=sk-fixture-env-secret\nWORK_DIR=%s\n' "$sws" > "$src/.env"
chmod 600 "$src/.env"
printf 'apiVersion: v1\nkind: Config\nfixture-kube-dev\n' > "$shome/.kube/dev.yaml"
printf 'apiVersion: v1\nkind: Config\nfixture-kube-prod\n' > "$shome/.kube/prod.yaml"
printf -- '-----BEGIN FIXTURE KEY-----\nfixture-ssh-private\n-----END FIXTURE KEY-----\n' > "$shome/.ssh/id_fixture"
printf 'ssh-ed25519 AAAAfixture user@host\n' > "$shome/.ssh/id_fixture.pub"
printf 'Host git.example.test\n  IdentityFile ~/.ssh/id_fixture\n' > "$shome/.ssh/config"
printf 'git.example.test ssh-ed25519 AAAAfixture\n' > "$shome/.ssh/known_hosts"
chmod 600 "$shome/.kube"/* "$shome/.ssh/id_fixture"
printf -- '---\nname: alpha\n---\nRuns curl only.\n' > "$shome/.claude/skills/alpha/SKILL.md"
printf -- '---\nname: beta\n---\nRuns kubectl.\n' > "$shome/.claude/skills/beta/SKILL.md"
printf '#!/usr/bin/env bash\ndocker compose up -d\n' > "$shome/.claude/skills/beta/test.sh"
printf 'FIXTURE_SKILL_SECRET=do-not-print-me\n' > "$shome/.claude/skills/beta/.env"
printf '{"skills":{"alpha":{"source":"owner/repo","skillPath":"skills/alpha"}}}\n' > "$shome/.agents/.skill-lock.json"
printf -- '---\nname: gamma\n---\nThis skill shells out to docker at runtime.\n' > "$sws/.claude/skills/gamma/SKILL.md"
printf -- '---\nname: delta\n---\nPure helm.\n' > "$sws/skills/delta/SKILL.md"
printf '[Service]\nExecStart=/usr/lib/node_modules/cc-connect/bin/cc-connect\nEnvironmentFile=%s/.env\nEnvironment="CC_LOG_FILE=/var/log/x"\n' "$src" > "$shome/.config/systemd/user/cc-connect.service"
COLLECT="$im/skills/import-instance/scripts/collect.sh"
inv="$(bash "$COLLECT" --home "$shome" "$src" 2>"$im/collect.err")"; rc=$?
[ "$rc" -eq 0 ] && ok "collect exits 0 on the fixture" || bad "collect exits 0 on the fixture" "rc=$rc $(cat "$im/collect.err")"
grep -q "^home	$shome$" <<<"$inv" && grep -q "^work_dir	$sws$" <<<"$inv" \
	&& ok "collect reports home and work_dir" || bad "collect reports home and work_dir" "$inv"
grep -q '^env_key	FEISHU_APP_SECRET$' <<<"$inv" && ! grep -q 'fixture-feishu-secret' <<<"$inv" \
	&& ok "collect lists .env key names and no values" || bad "collect lists .env key names and no values" ""
grep -q '^kube_file	dev.yaml	' <<<"$inv" && grep -q '^kube_file	prod.yaml	' <<<"$inv" \
	&& ok "collect lists kubeconfig files" || bad "collect lists kubeconfig files" "$inv"
grep -q '^ssh_key	id_fixture$' <<<"$inv" && grep -q '^ssh_pub	id_fixture.pub$' <<<"$inv" && grep -q '^ssh_config	config$' <<<"$inv" && ! grep -qE '^ssh_(key|config)	known_hosts' <<<"$inv" \
	&& ok "collect tells private keys from public keys, config and known_hosts" || bad "collect tells private keys from public keys, config and known_hosts" "$inv"
! grep -q 'fixture-ssh-private' <<<"$inv" && ! grep -q 'fixture-kube-dev' <<<"$inv" \
	&& ok "collect never prints credential file contents" || bad "collect never prints credential file contents" ""
grep -q '^user_skill	alpha	-$' <<<"$inv" && grep -q '^user_skill	beta	test.sh$' <<<"$inv" && grep -q "^skill_lock	$shome/.agents/.skill-lock.json$" <<<"$inv" \
	&& ok "collect lists user-level skills with docker hits and the skill lock" || bad "collect lists user-level skills with docker hits and the skill lock" "$inv"
grep -q $'^skill_cred\tbeta\t.env$' <<<"$inv" && ! grep -q 'do-not-print-me' <<<"$inv" \
	&& ok "collect flags a credential-looking file under a user skill without reading it" || bad "collect flags a credential-looking file under a user skill without reading it" "$inv"
grep -q '^ws_skill	.claude/skills/gamma	SKILL.md$' <<<"$inv" && grep -q '^ws_skill	skills/delta	-$' <<<"$inv" \
	&& ok "collect lists workspace skills with their docker hits" || bad "collect lists workspace skills with their docker hits" "$inv"
grep -q '^unit	EnvironmentFile	' <<<"$inv" && grep -q '^unit	Environment	CC_LOG_FILE$' <<<"$inv" \
	&& ok "collect reads the systemd unit keys, not the values" || bad "collect reads the systemd unit keys, not the values" "$inv"
grep -q '^tool	git	' <<<"$inv" && ok "collect reports tool versions" || bad "collect reports tool versions" "$inv"
sed -n '/^__AGENTBOX_CONFIG_BEGIN__$/,/^__AGENTBOX_CONFIG_END__$/p' <<<"$inv" | grep -q '^mode = "bypassPermissions"$' \
	&& ok "collect embeds config.toml between the markers" || bad "collect embeds config.toml between the markers" ""
bash "$COLLECT" --home "$shome" "$im/nosuch" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 2 ] && ok "collect exits 2 when config.toml is missing" || bad "collect exits 2 when config.toml is missing" "rc=$rc"
# Read-only by construction: no redirection other than to stderr or /dev/null, and none of the
# commands that change a file system. Comment lines are skipped; the help heredoc must avoid them.
hits="$(grep -vE '^[[:space:]]*#' "$IM_SRC/collect.sh" | sed -E 's#2>/dev/null|>/dev/null|>&2|2>&1|</dev/null##g' | grep -E '(^|[^0-9&])>' || true)"
[ -z "$hits" ] && ok "collect.sh has no redirection that could write a file" || bad "collect.sh has no redirection that could write a file" "$hits"
hits="$(grep -vE '^[[:space:]]*#' "$IM_SRC/collect.sh" | grep -nwE 'tee|rm|chmod|chown|systemctl|mkdir|install|mv|cp|truncate|sed -i' || true)"
[ -z "$hits" ] && ok "collect.sh calls no command that writes" || bad "collect.sh calls no command that writes" "$hits"
grep -q 'HOME=/dev/null' "$IM_SRC/collect.sh" \
	&& ok "collect.sh probes tools with an unwritable HOME so third-party binaries cannot write on the source" \
	|| bad "collect.sh probes tools with an unwritable HOME so third-party binaries cannot write on the source" ""
# Remote arguments (source dir, --home) must be shell-escaped before they reach the source host,
# and rssh (the one place every remote command goes through) must actually be used, not dead code.
grep -q "printf '%q'" "$IM_SRC/import-instance.sh" \
	&& ok "remote arguments are shell-escaped before they reach the source host" \
	|| bad "remote arguments are shell-escaped before they reach the source host" "no printf '%q' found"
rssh_hits="$(grep -c 'rssh' "$IM_SRC/import-instance.sh")"
[ "$rssh_hits" -ge 2 ] && ok "rssh is defined and actually used" || bad "rssh is defined and actually used" "count=$rssh_hits"

# plan on the fixture: read-only, offline, and every mapping decision visible in the text
AGENTBOX_IMPORT_SOCKS=127.0.0.1:1 bash "$IMPORT" --local --home "$shome" plan "$src" > "$im/plan.out" 2>"$im/plan.err"; rc=$?
[ "$rc" -eq 0 ] && ok "local plan exits 0 even with an unusable SOCKS proxy (no connection)" || bad "local plan exits 0 even with an unusable SOCKS proxy (no connection)" "rc=$rc $(cat "$im/plan.err")"
plan="$(cat "$im/plan.out")"
for s in '== artifacts' '== config rewrites' '== file credentials' '== skills' '== tools' '== red items'; do
	grep -q "^$s" <<<"$plan" && ok "plan has section '$s'" || bad "plan has section '$s'" ""
done
grep -q 'work_dir.*\${WORK_DIR}' <<<"$plan" && ok "plan rewrites work_dir to \${WORK_DIR}" || bad "plan rewrites work_dir to \${WORK_DIR}" "$plan"
grep -qE 'ANTHROPIC_MODEL.*\$\{ANTHROPIC_MODEL\}.*literal' <<<"$plan" && ok "plan turns a literal into a placeholder carried to env" || bad "plan turns a literal into a placeholder carried to env" "$plan"
grep -qE 'GATEWAY_ADMIN_TOKEN.*secret' <<<"$plan" && ! grep -q 'sk-fixture-secret-in-config' <<<"$plan$(cat "$im/plan.err")" \
	&& ok "plan flags a secret literal in config without printing it" || bad "plan flags a secret literal in config without printing it" "$plan"
grep -qE 'EXTRA_API_SECRET.*secret' <<<"$plan" && ! grep -q 'fixture-single-quoted' <<<"$plan$(cat "$im/plan.err")" \
	&& ok "plan flags a single-quoted secret literal without printing it" || bad "plan flags a single-quoted secret literal without printing it" "$plan"
grep -q 'KUBECONFIG.*/state/.kube/dev.yaml:/state/.kube/prod.yaml' <<<"$plan" && ok "plan maps KUBECONFIG to the copied home" || bad "plan maps KUBECONFIG to the copied home" "$plan"
grep -qE 'HTTPS_PROXY.*egress' <<<"$plan" && ok "plan warns that proxy values may not apply to the new host" || bad "plan warns that proxy values may not apply to the new host" "$plan"
grep -qE 'CLAUDE_CODE_MAX_CONTEXT_TOKENS.*literal carried to env' <<<"$plan" \
	&& ok "TOKEN inside a longer identifier is not treated as a secret" || bad "TOKEN inside a longer identifier is not treated as a secret" "$plan"
sed -n '/^== red items/,$p' <<<"$plan" | grep -q 'CLAUDE_CODE_MAX_CONTEXT_TOKENS' \
	&& bad "CLAUDE_CODE_MAX_CONTEXT_TOKENS is not a red item" "found in red items" || ok "CLAUDE_CODE_MAX_CONTEXT_TOKENS is not a red item"
grep -qE '^ *WORK_DIR.*discard' <<<"$plan" && ok "plan discards .env keys the config does not reference" || bad "plan discards .env keys the config does not reference" "$plan"
grep -q 'id_fixture .*home/.ssh/id_fixture' <<<"$plan" && grep -q 'id_fixture.pub .*home/.ssh/id_fixture.pub' <<<"$plan" && grep -q '\.ssh/config .*home/.ssh/config' <<<"$plan" \
	&& grep -q '\.kube/dev.yaml .*home/.kube/dev.yaml' <<<"$plan" && ! grep -q 'GIT_SSH_COMMAND' <<<"$plan" && ! grep -q '/agent/ssh_key' <<<"$plan" \
	&& ok "plan lands every .ssh and .kube file in the home layer and adds no GIT_SSH_COMMAND" || bad "plan lands every .ssh and .kube file in the home layer and adds no GIT_SSH_COMMAND" "$plan"
grep -qE 'alpha.*reinstalled from the manifest' <<<"$plan" && grep -qE 'beta.*test.sh' <<<"$plan" && ok "plan reinstalls user skills from the manifest and lists docker in self-tests" || bad "plan reinstalls user skills from the manifest and lists docker in self-tests" "$plan"
grep -qE 'gamma.*SKILL.md' <<<"$plan" && sed -n '/^== red items/,$p' <<<"$plan" | grep -q 'gamma' \
	&& ok "docker in a skill's runtime path is a red item" || bad "docker in a skill's runtime path is a red item" "$plan"
sed -n '/^== red items/,$p' <<<"$plan" | grep -q 'bypassPermissions' && ok "bypassPermissions is a red item" || bad "bypassPermissions is a red item" "$plan"
red="$(sed -n '/^== red items/,$p' <<<"$plan")"
grep -q 'beta' <<<"$red" && grep -q '\.env' <<<"$red" \
	&& ok "a credential-looking file under a skill is a red item" || bad "a credential-looking file under a skill is a red item" "$plan"
! grep -q 'do-not-print-me' <<<"$plan$(cat "$im/plan.err")" \
	&& ok "a skill's credential-looking file content never appears in plan output" || bad "a skill's credential-looking file content never appears in plan output" ""
grep -qE '^ *git .*(system|not in lock)' <<<"$plan" && ok "tool table classifies git" || bad "tool table classifies git" "$plan"
grep -qE 'allow_from|admin_from' <<<"$plan" && ok "plan reminds that open_ids are per app" || bad "plan reminds that open_ids are per app" "$plan"
! grep -q 'fixture-feishu-secret' <<<"$plan$(cat "$im/plan.err")" && ! grep -q 'sk-fixture-env-secret' <<<"$plan$(cat "$im/plan.err")" \
	&& ok "plan output carries no value from the source .env" || bad "plan output carries no value from the source .env" ""
# tool coverage against the real lock files: a covered tool and a not-in-lock tool
tinv="$im/tools.inv"; { echo "$inv" | grep -v '^tool	'; printf 'tool\tkubectl\t/usr/bin/kubectl\tClient Version: v1.36.4\ntool\tfoo\t/usr/bin/foo\tfoo 9.9\ntool\tdocker\t/usr/bin/docker\tDocker version 29.7.2\ntool\tcli\t/usr/bin/cli\tcli 1.0\ntool\thelm\t/usr/local/bin/helm\t?\n'; } > "$tinv"
tplan="$(python3 "$IM_SRC/render.py" --inventory "$tinv" --lock "$ROOT/mise.lock" --lock "$ROOT/mise.claude.lock" --name t 2>&1)"
grep -qE '^ *kubectl .*covered' <<<"$tplan" && grep -qE '^ *foo .*not in lock' <<<"$tplan" && sed -n '/^== red items/,$p' <<<"$tplan" | grep -q 'foo' \
	&& ok "tool coverage marks covered and not-in-lock tools, the latter red" || bad "tool coverage marks covered and not-in-lock tools, the latter red" "$tplan"
sed -n '/^== red items/,$p' <<<"$tplan" | grep -q 'docker' && ok "docker on the source is always a red item" || bad "docker on the source is always a red item" "$tplan"
grep -qE '^ *cli .*ambiguous' <<<"$tplan" && grep -q 'cli/cli' <<<"$tplan" && grep -q 'gitlab-org/cli' <<<"$tplan" && sed -n '/^== red items/,$p' <<<"$tplan" | grep -q 'cli' \
	&& ok "an ambiguous tool-name match is flagged, not silently reported as not in lock" || bad "an ambiguous tool-name match is flagged, not silently reported as not in lock" "$tplan"
grep -qE '^ *helm .*unknown' <<<"$tplan" && ! grep -qE '^ *helm .*major differs' <<<"$tplan" \
	&& ok "a failed version probe is reported unknown, not major differs" || bad "a failed version probe is reported unknown, not major differs" "$tplan"
# Every LOCK_ALIAS id (the bare node/go/python ids excepted) must resolve in one of the shipped
# lock files, or the tool-coverage table would silently report "not in lock" for something that is
# actually pinned -- render.py's own load_lock() decides what "resolves" means here.
lock_check="$(python3 - "$IM_SRC/render.py" "$ROOT/mise.lock" "$ROOT/mise.claude.lock" "$ROOT/mise.pi.lock" <<'PY'
import importlib.util, sys
render_path, *lock_paths = sys.argv[1:]
spec = importlib.util.spec_from_file_location("render", render_path)
render = importlib.util.module_from_spec(spec)
spec.loader.exec_module(render)
lock = render.load_lock(lock_paths)
missing = sorted({v for v in render.LOCK_ALIAS.values() if v not in ("node", "go", "python") and v not in lock})
print("\n".join(missing))
PY
)"
[ -z "$lock_check" ] && ok "every LOCK_ALIAS id exists in a shipped lock file" || bad "every LOCK_ALIAS id exists in a shipped lock file" "$lock_check"
# multi-line (triple-quoted) TOML strings are passed through untouched, not misparsed
minv="$im/multiline.inv"
{
	printf 'owner\ttester\nuid\t501\nhome\t/home/tester\nwork_dir\t/home/tester/ws\n'
	printf '__AGENTBOX_CONFIG_BEGIN__\n[projects.agent.options]\nwork_dir = "/home/tester/ws"\n\n[projects.agent.options.env]\nNOTE = """\nline1\n"""\n__AGENTBOX_CONFIG_END__\n'
} > "$minv"
mplan="$(python3 "$IM_SRC/render.py" --inventory "$minv" --lock "$ROOT/mise.lock" --name t 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && sed -n '/^== red items/,$p' <<<"$mplan" | grep -q 'NOTE' && ! grep -qE 'NOTE.*\$\{NOTE\}' <<<"$mplan" \
	&& ok "a multi-line TOML string is left to a human, not misparsed as an empty rewrite" || bad "a multi-line TOML string is left to a human, not misparsed as an empty rewrite" "rc=$rc $mplan"
# a source config that sets GIT_SSH_COMMAND with a key path under its home must be rewritten in
# place to the copied home, not duplicated (a second line would break the TOML) and never lifted
# into env as a literal with the source's path.
gsinv="$im/gitssh.inv"
{
	printf 'owner\ttester\nuid\t501\nhome\t/home/tester\nwork_dir\t/home/tester/ws\nssh_key\tid_x\n'
	printf '__AGENTBOX_CONFIG_BEGIN__\n[projects.agent.options]\nwork_dir = "/home/tester/ws"\n\n[projects.agent.options.env]\nGIT_SSH_COMMAND = "ssh -i /home/tester/.ssh/k"\n__AGENTBOX_CONFIG_END__\n'
} > "$gsinv"
gsout="$im/gitssh-out"; mkdir -p "$gsout"; : > "$gsout/env"
gserr="$(python3 "$IM_SRC/render.py" --inventory "$gsinv" --lock "$ROOT/mise.lock" --name t --out "$gsout" --copy-list "$im/gitssh-copies" --template "$ROOT/examples/demo/docker-compose.yaml" 2>&1 >/dev/null)"; rc=$?
[ "$rc" -eq 0 ] && ok "render.py exits 0 when the source already sets GIT_SSH_COMMAND" || bad "render.py exits 0 when the source already sets GIT_SSH_COMMAND" "rc=$rc $gserr"
python3 - "$gsout/config.toml" <<'PY' && ok "GIT_SSH_COMMAND is rewritten in place to the copied home, not duplicated" || bad "GIT_SSH_COMMAND is rewritten in place to the copied home, not duplicated" "see config.toml"
import sys, tomllib
c = tomllib.load(open(sys.argv[1], "rb"))
e = c["projects"]["agent"]["options"]["env"]
assert e["GIT_SSH_COMMAND"] == "ssh -i /state/.ssh/k", e["GIT_SSH_COMMAND"]
PY
# a non-default key name that nothing points at is a red item; a single ~/.kube/config drops KUBECONFIG
oddinv="$im/odd.inv"
{
	printf 'owner\ttester\nuid\t501\nhome\t/home/tester\nwork_dir\t/home/tester/ws\nssh_key\tid_x\nkube_file\tconfig\t10\n'
	printf '__AGENTBOX_CONFIG_BEGIN__\n[projects.agent.options]\nwork_dir = "/home/tester/ws"\n\n[projects.agent.options.env]\nKUBECONFIG = "~/.kube/config"\n__AGENTBOX_CONFIG_END__\n'
} > "$oddinv"
oplan="$(python3 "$IM_SRC/render.py" --inventory "$oddinv" --lock "$ROOT/mise.lock" --name t 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && sed -n '/^== red items/,$p' <<<"$oplan" | grep -q 'id_x' \
	&& ok "a non-default ssh key name with no .ssh/config is a red item" || bad "a non-default ssh key name with no .ssh/config is a red item" "rc=$rc $oplan"
grep -qE 'KUBECONFIG .*dropped' <<<"$oplan" && ok "a single ~/.kube/config drops KUBECONFIG (default path)" || bad "a single ~/.kube/config drops KUBECONFIG (default path)" "$oplan"
! grep -q '^GIT_SSH_COMMAND=' "$gsout/env" \
	&& ok "env does not gain a duplicate GIT_SSH_COMMAND literal with the source's key path" || bad "env does not gain a duplicate GIT_SSH_COMMAND literal with the source's key path" "$(cat "$gsout/env")"
# argparse usage errors and missing files exit clean, no Python traceback
out="$(python3 "$IM_SRC/render.py" --lock "$ROOT/mise.lock" --name t 2>&1 >/dev/null)"; rc=$?
[ "$rc" -eq 1 ] && [[ "$out" == Error:* ]] && ok "render.py without --inventory exits 1 with an Error: line" || bad "render.py without --inventory exits 1 with an Error: line" "rc=$rc $out"
out="$(python3 "$IM_SRC/render.py" --inventory "$im/nosuch.inv" --lock "$ROOT/mise.lock" --name t 2>&1 >/dev/null)"; rc=$?
[ "$rc" -eq 2 ] && grep -q 'Error:' <<<"$out" && ! grep -q 'Traceback' <<<"$out" \
	&& ok "render.py exits 2 on a missing inventory file, no traceback" || bad "render.py exits 2 on a missing inventory file, no traceback" "rc=$rc $out"
# ~/.gnupg keeps its own line and its own reason, distinct from the state-volume note
grep -qE '\.gnupg.*docs/CREDENTIALS\.md' <<<"$plan" && ok "plan explains the .gnupg credential channel separately" || bad "plan explains the .gnupg credential channel separately" "$plan"

# import on the fixture: files land only under the target, secrets only in files, plan on stdout
touch "$im/marker"; sleep 1
tgt="$im/repo/hosts/h1/instances/srcops"
HOME="$im/fakehome" AGENTBOX_DEPLOY_REPO="$im/repo" bash "$IMPORT" --local --home "$shome" import --host h1 --name srcops "$src" > "$im/import.out" 2>"$im/import.err"; rc=$?
[ "$rc" -eq 0 ] && ok "local import exits 0" || bad "local import exits 0" "rc=$rc $(cat "$im/import.err")"
[ -f "$tgt/docker-compose.yaml" ] && [ -f "$tgt/config.toml" ] && [ -f "$tgt/env" ] && [ -f "$tgt/home/.kube/dev.yaml" ] && [ -f "$tgt/home/.kube/prod.yaml" ] \
	&& [ -f "$tgt/home/.ssh/id_fixture" ] && [ -f "$tgt/home/.ssh/id_fixture.pub" ] && [ -f "$tgt/home/.ssh/config" ] && [ ! -e "$tgt/home/.ssh/known_hosts" ] \
	&& [ ! -e "$tgt/ssh_key" ] && [ -z "$(find "$tgt" -maxdepth 1 -name 'kubeconfig-*')" ] \
	&& [ -f "$tgt/skills-lock.json" ] && [ ! -e "$tgt/claude" ] \
	&& ok "import writes compose, config, env, the home layer and the skill manifest" || bad "import writes compose, config, env, the home layer and the skill manifest" "$(find "$tgt" 2>/dev/null)"
[ "$(fmode "$tgt/env")" = 600 ] && [ "$(fmode "$tgt/home/.ssh/id_fixture")" = 600 ] \
	&& [ "$(fmode "$tgt/home/.kube/dev.yaml")" = 600 ] \
	&& ok "env and home layer files land as 0600" || bad "env and home layer files land as 0600" ""
grep -q '^FEISHU_APP_SECRET=fixture-feishu-secret$' "$tgt/env" && grep -q '^ANTHROPIC_MODEL=vendor/model-x$' "$tgt/env" \
	&& grep -q '^GATEWAY_ADMIN_TOKEN=sk-fixture-secret-in-config$' "$tgt/env" && grep -q '^HTTPS_PROXY=http://proxy.example.test:7890$' "$tgt/env" \
	&& ok "env keeps the source values and gains the lifted literals" || bad "env keeps the source values and gains the lifted literals" "$(sed 's/=.*/=<v>/' "$tgt/env")"
! grep -q '^WORK_DIR=' "$tgt/env" && ok "env drops WORK_DIR" || bad "env drops WORK_DIR" ""
grep -q 'fixture-ssh-private' "$tgt/home/.ssh/id_fixture" && grep -q 'fixture-kube-prod' "$tgt/home/.kube/prod.yaml" \
	&& ok "credential files are copied verbatim" || bad "credential files are copied verbatim" ""
python3 - "$tgt/config.toml" <<'PY' && ok "rewritten config parses and carries the new shape" || bad "rewritten config parses and carries the new shape" "see config.toml"
import sys, tomllib
c = tomllib.load(open(sys.argv[1], "rb")); p = c["projects"][0]; o = p["agent"]["options"]; e = o["env"]
assert o["work_dir"] == "${WORK_DIR}", o["work_dir"]
assert e["ANTHROPIC_MODEL"] == "${ANTHROPIC_MODEL}" and e["GATEWAY_ADMIN_TOKEN"] == "${GATEWAY_ADMIN_TOKEN}"
assert e["KUBECONFIG"] == "/state/.kube/dev.yaml:/state/.kube/prod.yaml", e["KUBECONFIG"]
assert "GIT_SSH_COMMAND" not in e, e["GIT_SSH_COMMAND"]
assert e["ANTHROPIC_AUTH_TOKEN"] == "${ANTHROPIC_AUTH_TOKEN}"
assert p["platforms"][0]["options"]["allow_from"] == "ou_fixture_user"
assert c["log"]["level"] == "info" and o["mode"] == "bypassPermissions"
PY
grep -q '^work_dir = "${WORK_DIR}" # keep this comment$' "$tgt/config.toml" && ok "rewrite keeps trailing comments" || bad "rewrite keeps trailing comments" "$(grep work_dir "$tgt/config.toml")"
diff <(grep -vE '^(work_dir|ANTHROPIC_MODEL|GATEWAY_ADMIN_TOKEN|EXTRA_API_SECRET|KUBECONFIG|HTTPS_PROXY|NO_PROXY|CLAUDE_CODE_MAX_CONTEXT_TOKENS|GIT_SSH_COMMAND) ' "$src/config.toml") <(grep -vE '^(work_dir|ANTHROPIC_MODEL|GATEWAY_ADMIN_TOKEN|EXTRA_API_SECRET|KUBECONFIG|HTTPS_PROXY|NO_PROXY|CLAUDE_CODE_MAX_CONTEXT_TOKENS|GIT_SSH_COMMAND) ' "$tgt/config.toml") >/dev/null \
	&& ok "every line outside the rewritten keys is preserved verbatim" || bad "every line outside the rewritten keys is preserved verbatim" "$(diff "$src/config.toml" "$tgt/config.toml")"
! grep -qE 'fixture-feishu-secret|sk-fixture-env-secret|sk-fixture-secret-in-config|fixture-ssh-private' "$im/import.out" "$im/import.err" \
	&& ok "import prints no secret on stdout or stderr" || bad "import prints no secret on stdout or stderr" ""
stray="$(find "$im" -newer "$im/marker" -type f -not -path "$tgt/*" -not -path "$im/import.*" 2>/dev/null)"
[ -z "$stray" ] && [ ! -e "$im/fakehome" ] && ok "import writes nothing outside the target instance directory" || bad "import writes nothing outside the target instance directory" "$stray"
icf="$tgt/docker-compose.yaml"
grep -q 'image: ghcr.io/chinayin/agentbox:${AGENTBOX_VERSION}$' "$icf" \
	&& grep -q '^      - ./home:/agent/home:ro$' "$icf" && grep -q '^      - ./skills-lock.json:/agent/skills-lock.json:ro$' "$icf" \
	&& [ "$(grep -c '/agent/' "$icf")" -eq 3 ] \
	&& ok "imported compose mounts the home layer and the skill manifest, no per-file credential mount" \
	|| bad "imported compose mounts the home layer and the skill manifest, no per-file credential mount" "$(cat "$icf" 2>/dev/null)"
! grep -q 'add under' "$im/import.out" && ok "import prints the plan only, no compose snippet to paste" || bad "import prints the plan only, no compose snippet to paste" ""
check_instance_compose "import-instance" "$icf" srcops
bash "$IMPORT" --local --home "$shome" --repo "$im/repo" import --host h1 --name srcops "$src" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 1 ] && ok "import refuses an existing target (exit 1)" || bad "import refuses an existing target (exit 1)" "rc=$rc"
# the imported instance satisfies the deploy skill's local validation as-is
env -u AGENTBOX_DEPLOY_REPO bash "$DP_SRC" --repo "$im/repo" --dry-run plan h1 srcops >/dev/null 2>"$im/dp.err"; rc=$?
[ "$rc" -eq 0 ] && ok "deploy plan accepts the imported instance without edits" || bad "deploy plan accepts the imported instance without edits" "rc=$rc $(cat "$im/dp.err")"

# a render failure (unparseable rewritten config.toml) must not leave a half-written target
mkdir -p "$im/src/broken"
cp "$src/config.toml" "$src/.env" "$im/src/broken/"
printf 'broken =\n' >> "$im/src/broken/config.toml"
bash "$IMPORT" --local --home "$shome" --repo "$im/repo" import --host h1 --name broken "$im/src/broken" >/dev/null 2>"$im/broken.err"; rc=$?
[ "$rc" -ne 0 ] && grep -q 'Error:' "$im/broken.err" && grep -q 'does not parse' "$im/broken.err" && [ ! -e "$im/repo/hosts/h1/instances/broken" ] \
	&& ok "a render failure leaves no half-written target directory" || bad "a render failure leaves no half-written target directory" "rc=$rc $(cat "$im/broken.err") $(find "$im/repo/hosts/h1/instances/broken" 2>/dev/null)"

group "template hygiene"
# examples/*/home/ is a home layer with placeholder credentials only: every key-like value must be an
# empty string or a vendor prefix followed by x's. A real-looking key here would be a leak in git.
home_leak=""
while IFS= read -r f; do
	while IFS= read -r v; do
		[ -z "$v" ] || [[ "$v" =~ ^[A-Za-z]{0,4}x{8,}$ ]] || home_leak="${home_leak} ${f#"$ROOT"/}:${v:0:6}..."
	done < <(grep -hoE '(aws_access_key_id|aws_secret_access_key|access_key_id|access_key_secret|access-key|secret-key|secretId|secretKey)"? *[=:] *"?[^", ]*' "$f" | sed -E 's/^[^=:]*[=:] *"?//')
done < <(find "$ROOT"/examples/*/home -type f 2>/dev/null)
[ -z "$home_leak" ] && ok "examples/*/home carries placeholder credentials only" || bad "examples/*/home carries placeholder credentials only" "$home_leak"
# GitHub push protection matches on shape, not on value: AKID followed by 32 characters is a Tencent
# Cloud SecretId even when the 32 are x's, and the push is refused. Placeholders stay shorter than
# the real format.
! grep -rqE 'AKID[A-Za-z0-9]{32}|AKIA[A-Z0-9]{16}|LTAI[A-Za-z0-9]{16,}' "$ROOT"/examples \
	&& ok "example placeholders do not match a real key shape" || bad "example placeholders do not match a real key shape" "$(grep -rnoE 'AKID[A-Za-z0-9]{32}|AKIA[A-Z0-9]{16}|LTAI[A-Za-z0-9]{16,}' "$ROOT"/examples | head -3)"
! grep -rqE '"account_id": *"[0-9]*[1-9][0-9]{5,}"|account_id: *"?[0-9]*[1-9][0-9]{5,}' "$ROOT"/examples/*/home 2>/dev/null \
	&& ok "examples/*/home names no real account id" || bad "examples/*/home names no real account id" "$(grep -rnE 'account_id' "$ROOT"/examples/*/home | head -3)"
check_instance_compose "examples/multicloud" "$ROOT/examples/multicloud/docker-compose.yaml" multicloud
for a in aliyun aws volc qcloud; do
	[ -f "$ROOT/examples/multicloud/workspace/.claude/agents/${a}.md" ] && grep -q "^name: ${a}$" "$ROOT/examples/multicloud/workspace/.claude/agents/${a}.md" \
		&& ok "examples/multicloud ships the ${a} subagent the lead prompt names" || bad "examples/multicloud ships the ${a} subagent the lead prompt names" ""
done
for f in "$ROOT"/examples/*/config.toml; do
	n="$(basename "$f")"
	grep -qE '=[[:space:]]*"(sk-[A-Za-z0-9]|cli_[A-Za-z0-9]{10,})' "$f" && bad "${n} has no plaintext secrets" "a value that looks real was found" || ok "${n} has no plaintext secrets"
	grep -qE '^[[:space:]]*allow_from[[:space:]]*=[[:space:]]*"\*"' "$f" && bad "${n} does not use allow_from=\"*\"" "a template must not demonstrate allow-all" || ok "${n} does not use allow_from=\"*\""
	grep -qE '^[[:space:]]*mode[[:space:]]*=[[:space:]]*"bypassPermissions"' "$f" && bad "${n} does not default to bypassPermissions" "the template default should be acceptEdits" || ok "${n} does not default to bypassPermissions"
done
[ -f "$DEMO_ENV" ] && ok "the instance secret template ends in .example" || bad "the instance secret template ends in .example" "missing"
# The demo compose template is what both generators cut from and what deploy.sh's check_compose
# enforces; the two must agree on the shared block or every generated instance fails plan.
dc="$ROOT/examples/demo/docker-compose.yaml"
grep -q 'cap_drop: \[ALL\]' "$dc" && grep -q 'no-new-privileges:true' "$dc" && grep -qE 'pids: [0-9]+' "$dc" \
	&& grep -q 'external: true' "$dc" && grep -q 'image: ghcr.io/chinayin/agentbox:${AGENTBOX_VERSION}$' "$dc" \
	&& grep -q '^  env_file: \[./env\]$' "$dc" && grep -q '^      - ./config.toml:/agent/config.toml:ro$' "$dc" \
	&& grep -q '^  environment: {AGENTBOX_PROFILE: "${AGENTBOX_PROFILE:-global}", TZ: "${TZ:-UTC}"}$' "$dc" \
	&& grep -qE '^  healthcheck: .*api\.sock' "$dc" \
	&& ok "the demo compose template carries the shared block deploy.sh enforces" || bad "the demo compose template carries the shared block deploy.sh enforces" ""
ls "$ROOT"/examples/*/env "$ROOT/.env" >/dev/null 2>&1 && bad "no real env file in the repo" "an env file without .example was found" || ok "no real env file in the repo"

group "workflow invariants"

WFS=("$ROOT"/.github/workflows/*.yml)

# ${github.workflow} inside a concurrency group resolves to the CALLER's workflow name under
# workflow_call, so release.yml calling ci.yml produced two identical groups and the called job
# deadlocked against its own parent run: instant failure, no logs, no ci job. Prefixes stay literal.
hits="$(grep -n -A2 '^concurrency:' "${WFS[@]}" | grep 'group:' | grep 'github\.workflow' || true)"
[ -z "$hits" ] && ok "no concurrency group is keyed on github.workflow" \
	|| bad "no concurrency group is keyed on github.workflow" "use a literal prefix: $hits"

# Even with literal prefixes, the caller and the workflow it calls must not land on the same group.
ci_grp="$(grep -A1 '^concurrency:' "$ROOT/.github/workflows/ci.yml" | sed -n 's/.*group: *//p')"
rel_grp="$(grep -A1 '^concurrency:' "$ROOT/.github/workflows/release.yml" | sed -n 's/.*group: *//p')"
[ -n "$ci_grp" ] && [ -n "$rel_grp" ] && [ "$ci_grp" != "$rel_grp" ] \
	&& ok "ci.yml and release.yml use different concurrency groups" \
	|| bad "ci.yml and release.yml use different concurrency groups" "ci=[$ci_grp] release=[$rel_grp]"

BAKE="$ROOT/docker-bake.hcl"

# A cache export that fails (registry hiccup, a quota refusal, a revoked token) must not fail a
# release whose images already built and pushed.
ct="$(grep -h 'cache-to' "$BAKE" || true)"
bare="$(printf '%s\n' "$ct" | grep -v 'ignore-error=true' | grep 'type=registry' || true)"
[ -n "$ct" ] && [ -z "$bare" ] && ok "every cache-to carries ignore-error=true" \
	|| bad "every cache-to carries ignore-error=true" "cache-to=[$ct] missing=[$bare]"

# The cache ref must never be the image ref: mode=max would write cache blobs over the version tag
# the release just published.
grep -q 'CACHE_TO.*IMAGE\|ref=${IMAGE}' "$BAKE" \
	&& bad "the build cache never writes to the published image ref" "cache-to derives from IMAGE" \
	|| ok "the build cache never writes to the published image ref"

# Private packages share the account's Packages quota and a refused write degrades to a warning
# because of ignore-error, so the cache must be switched off while the repository is private.
grep -q 'github.event.repository.private' "$ROOT/.github/workflows/release.yml" \
	&& ok "release.yml disables the cache while the repo is private" \
	|| bad "release.yml disables the cache while the repo is private" "no visibility check found"

# Every bake target must name a stage that exists in the Dockerfile.
bake_targets="$(sed -n 's/^  target *= *"\([a-z0-9-]*\)".*/\1/p' "$BAKE" | sort -u)"
[ -n "$bake_targets" ] || bad "bake targets name real Dockerfile stages" "no target = line found in docker-bake.hcl"
missing=""
for t in $bake_targets; do
	grep -qE "^FROM .* AS ${t}\$" "$DF" || missing="${missing}${t} "
done
[ -n "$bake_targets" ] && [ -z "$missing" ] && ok "bake targets name real Dockerfile stages" \
	|| bad "bake targets name real Dockerfile stages" "not a stage in the Dockerfile: ${missing}"

# bake auto-loads docker-compose.yaml when no -f is given, and that file's env_file is gitignored,
# so every invocation must be explicit or it breaks on a clean clone.
callers="$(grep -rn 'buildx bake' "$ROOT/Makefile" "${WFS[@]}" | grep -v '\-f docker-bake.hcl' | grep -v '^\s*#' || true)"
[ -z "$callers" ] && ok "every buildx bake invocation passes -f" \
	|| bad "every buildx bake invocation passes -f" "$callers"

# Bake populates variables from the environment, so a variable named after a common shell variable
# silently absorbs it. A developer's HTTPS_PROXY on 127.0.0.1 would point at the build container.
captured="$(grep -nE '^variable "(HTTP_PROXY|HTTPS_PROXY|NO_PROXY|http_proxy|https_proxy|no_proxy|PATH|HOME|USER)"' "$BAKE" || true)"
[ -z "$captured" ] && ok "no bake variable is named after a common environment variable" \
	|| bad "no bake variable is named after a common environment variable" "prefix it with BUILD_: $captured"

# release.yml runs the gate by calling ci.yml, so ci.yml must keep offering workflow_call.
grep -q '^  workflow_call:' "$ROOT/.github/workflows/ci.yml" \
	&& ok "ci.yml is callable by release.yml (workflow_call)" \
	|| bad "ci.yml is callable by release.yml (workflow_call)" "release.yml's needs: ci would never start"

group "verify-profiles"

# Deploy-time check of an instance's cloud profiles (home/, laid out like ~) against its home/accounts.yaml
# (docs/design/CLOUD_ACCOUNTS.md).
# Fixture: a fake deploy repo plus stub CLIs, so the test needs no network and no real keys.
VP="$ROOT/.claude/skills/deploy/scripts/verify-profiles.sh"
vp="$TMP/vp"; mkdir -p "$vp/bin" "$vp/hosts/h/instances/i/home/.aws" "$vp/hosts/h/instances/i/home/.aliyun" "$vp/hosts/h/instances/i/home/.tccli"
cat > "$vp/hosts/h/instances/i/home/.aws/config" <<'INI'
[profile good]
aws_access_key_id = AKIAFIXTURE
aws_secret_access_key = fixture
[profile wrongkey]
aws_access_key_id = AKIAFIXTURE2
aws_secret_access_key = fixture
[profile unlisted]
aws_access_key_id = AKIAFIXTURE3
aws_secret_access_key = fixture
INI
cat > "$vp/hosts/h/instances/i/home/.aliyun/config.json" <<'JSON'
{"current": "none", "profiles": [{"name": "ali-good", "mode": "AK", "access_key_id": "LTAIFIXTURE", "access_key_secret": "x", "region_id": "cn-hangzhou"}, {"name": "none", "mode": "AK", "access_key_id": "", "access_key_secret": ""}], "meta_path": ""}
JSON
echo '{"secretId": "x", "secretKey": "y"}' > "$vp/hosts/h/instances/i/home/.tccli/qc.credential"
# Stub CLIs answer from the profile name; aws also proves it was pointed at the INSTANCE file.
cat > "$vp/bin/aws" <<'SH'
#!/usr/bin/env bash
case "${AWS_CONFIG_FILE:-}" in */instances/i/home/.aws/config) ;; *) echo nocfg; exit 0 ;; esac
for a in "$@"; do [ "$prev" = "--profile" ] && p="$a"; prev="$a"; done
case "$p" in good) echo 111111111111 ;; wrongkey) echo 999999999999 ;; *) exit 1 ;; esac
SH
cat > "$vp/bin/aliyun" <<'SH'
#!/usr/bin/env bash
for a in "$@"; do [ "$prev" = "--config-path" ] && c="$a"; prev="$a"; done
case "$c" in */instances/i/home/.aliyun/config.json) echo '{"AccountId":"2222"}' ;; *) echo '{"AccountId":"operator-home"}' ;; esac
SH
chmod +x "$vp/bin/aws" "$vp/bin/aliyun"
cat > "$vp/hosts/h/instances/i/home/accounts.yaml" <<'YAML'
- profile: good
  cloud: aws
  account_id: "111111111111"
- profile: wrongkey
  cloud: aws
  account_id: "111111111111"   # registry says one account, the key belongs to another
- profile: ali-good
  cloud: aliyun
  account_id: "2222"
- profile: ali-missing
  cloud: aliyun
  account_id: "3333"
- profile: qc
  cloud: qcloud
  account_id: "4444"
# - profile: commented-out
#   cloud: volc
#   account_id: "5555"
YAML
vp_path="$vp/bin:/usr/bin:/bin"
PATH="$vp_path" bash "$VP" --repo "$vp" h i > "$vp/out" 2> "$vp/err"; rc=$?
[ "$rc" -eq 1 ] && ok "verify-profiles exits 1 when any profile fails" || bad "verify-profiles exits 1 when any profile fails" "rc=$rc $(cat "$vp/err")"
grep -q '^aws good 111111111111 111111111111 PASS$' "$vp/out" && ok "a matching profile is reported PASS with both ids" || bad "a matching profile is reported PASS with both ids" "$(cat "$vp/out")"
grep -q '^aws wrongkey 111111111111 999999999999 FAIL$' "$vp/out" && grep -q 'wrongkey: registry says 111111111111 but the key belongs to 999999999999' "$vp/err" \
	&& ok "a key on another account is FAIL and names both accounts" || bad "a key on another account is FAIL and names both accounts" "$(cat "$vp/out" "$vp/err")"
grep -q '^aliyun ali-good 2222 2222 PASS$' "$vp/out" && ok "aliyun is checked through the instance file, not the operator's HOME" || bad "aliyun is checked through the instance file, not the operator's HOME" "$(cat "$vp/out")"
grep -q '^aliyun ali-missing 3333 - FAIL$' "$vp/out" && grep -q 'ali-missing: not present' "$vp/err" \
	&& ok "a registry entry absent from the profile file is FAIL" || bad "a registry entry absent from the profile file is FAIL" "$(cat "$vp/out" "$vp/err")"
grep -q '^qcloud qc 4444 - SKIP$' "$vp/out" && ok "a missing CLI gives SKIP, never PASS" || bad "a missing CLI gives SKIP, never PASS" "$(cat "$vp/out")"
! grep -q 'commented-out' "$vp/out" && ok "commented-out registry entries are ignored" || bad "commented-out registry entries are ignored" "$(cat "$vp/out")"
grep -q 'aws profile unlisted exists in the file but not in the registry' "$vp/err" && ok "a file profile missing from the registry is warned about" || bad "a file profile missing from the registry is warned about" "$(cat "$vp/err")"
! grep -q 'aliyun profile none exists' "$vp/err" && ! grep -q 'aliyun current profile' "$vp/err" \
	&& ok "an empty-key aliyun sentinel as current is neither dead weight nor an error" || bad "an empty-key aliyun sentinel as current is neither dead weight nor an error" "$(cat "$vp/err")"
# aliyun 3.5.0 refuses every command when current names no profile; catch it before deploy.
sed -i.bak 's/"current": "none"/"current": "nobody"/' "$vp/hosts/h/instances/i/home/.aliyun/config.json" && rm -f "$vp/hosts/h/instances/i/home/.aliyun/config.json.bak"
PATH="$vp_path" bash "$VP" --repo "$vp" h i > /dev/null 2> "$vp/err3"; rc=$?
[ "$rc" -eq 1 ] && grep -q 'aliyun current profile nobody does not exist' "$vp/err3" \
	&& ok "an aliyun current that names no profile is a FAIL" || bad "an aliyun current that names no profile is a FAIL" "rc=$rc $(cat "$vp/err3")"
! grep -q 'nocfg\|operator-home' "$vp/out" && ok "stub CLIs were pointed at the instance files" || bad "stub CLIs were pointed at the instance files" "$(cat "$vp/out")"
PATH="$vp_path" bash "$VP" --repo "$vp" h nope > /dev/null 2> "$vp/err2"; rc=$?
[ "$rc" -eq 2 ] && grep -q '^Error: home directory not found' "$vp/err2" && ok "a missing home directory is a precondition failure (exit 2)" || bad "a missing home directory is a precondition failure (exit 2)" "rc=$rc $(cat "$vp/err2")"
bash "$VP" h > /dev/null 2>&1; rc=$?
[ "$rc" -eq 1 ] && ok "verify-profiles without <instance> is a usage error" || bad "verify-profiles without <instance> is a usage error" "rc=$rc"

group "shell standards"

# Every shell script in the repo, gitignored skill .env files excluded (they hold no code).
SHELLS=("$ROOT/entrypoint.sh" "$ROOT"/scripts/*.sh "$ROOT"/.claude/skills/*/scripts/*.sh)

# gox-code-rules:shell -- a bare $VAR immediately followed by a non-ASCII byte is read as part of
# the variable name: with `set -u` the script dies, without it the value silently vanishes. It only
# bites on paths that print a localized or symbol-bearing string, so it survives every smoke test.
# Under LC_ALL=C, [^ -~] is exactly "not printable ASCII"; tab is excluded so indentation is ignored.
hits="$(LC_ALL=C grep -nE '\$[A-Za-z_][A-Za-z0-9_]*[^\t -~]' "${SHELLS[@]}" 2>/dev/null || true)"
[ -z "$hits" ] && ok "no bare \$VAR is followed by a non-ASCII byte" \
	|| bad "no bare \$VAR is followed by a non-ASCII byte" "brace them as \${VAR}: $hits"

# The status prefix has flip-flopped between `error:`, `错误:` and `Error:`. gox-code-rules:shell
# settles it: capitalized and English, so tools can grep, diff and paste it. Pin it here.
# The pattern is assembled from ${q} so this line does not match itself -- a self-matching
# assertion would fail forever and teach nothing.
q='"'
pat="${q}error: |${q}warning: |${q}ERR: |${q}WARN: |${q}错误: |${q}警告: "
hits="$(grep -rnE "${pat}" "${SHELLS[@]}" 2>/dev/null || true)"
[ -z "$hits" ] && ok "status output uses the Error:/Warning: prefixes" \
	|| bad "status output uses the Error:/Warning: prefixes" "$hits"

for f in "${SHELLS[@]}"; do
	n="${f#"$ROOT"/}"
	[ "$(head -1 "$f")" = "#!/usr/bin/env bash" ] && ok "${n} has the standard shebang" \
		|| bad "${n} has the standard shebang" "$(head -1 "$f")"
done

# test.sh is the documented exception: a failing assertion is a counted result, not a fatal error.
grep -q '^set -euo pipefail$' "$ENTRY" && ok "entrypoint.sh sets -euo pipefail" \
	|| bad "entrypoint.sh sets -euo pipefail" "missing"
grep -q '^set -uo pipefail$' "$ROOT/scripts/test.sh" && ok "test.sh sets -uo pipefail (no -e)" \
	|| bad "test.sh sets -uo pipefail (no -e)" "a failing assertion must not abort the run"

echo
echo "result: PASS=${PASS} FAIL=${FAIL}"
[ "$FAIL" -eq 0 ]
