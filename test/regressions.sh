#!/usr/bin/env bash
# One block per review finding, against a scripted stub. No account, no network.
#   AGYSWAP_BIN=/path/to/other/bin test/regressions.sh    test another copy
set -u
cd "$(dirname "$0")/.." || exit 2
ROOT=$PWD
BIN="${AGYSWAP_BIN:-$ROOT/bin}"
SWAP="$BIN/agyswap"
PROBE="$BIN/agyswap-probe"
T=$(mktemp -d) || exit 2
trap 'rm -rf "$T"' EXIT
unset AGYSWAP_SLOT AGYSWAP_NOTIFY_CMD AGYSWAP_DAILY_BUDGET_PCT AGYSWAP_WALL_PCT
export T SWAP PROBE PYTHONDONTWRITEBYTECODE=1
fails=0

ok()   { echo "  ok   - $1"; }
bad()  { echo "  FAIL - $1"; fails=$((fails+1)); }
check(){ if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (want '$3', got '$2')"; fi; }
near() { # near <name> <wall file> <seconds from now>
  local u; u=$(head -n1 "$2" 2>/dev/null)
  if [ -z "$u" ]; then bad "$1 (no wall)"; return; fi
  local d=$(( u - $(date +%s) - $3 ))
  if [ "$d" -ge -60 ] && [ "$d" -le 180 ]; then ok "$1"; else bad "$1 (want +$3 s, got +$(( u - $(date +%s) )) s)"; fi
}

# --- the stub: runs $T/call for a normal call, answers /quota from $T/quota ----
mkdir -p "$T/stub"
cat > "$T/stub/agy" <<'STUB'
#!/usr/bin/env bash
slot=$(basename "$HOME"); export slot
echo "$slot $*" >> "$T/calls"
if [ "${1:-}" = "-p" ] && [ "${2:-}" = "/quota" ]; then
  [ -f "$T/hook-$slot" ] && { h="$T/hook-$slot"; mv "$h" "$h.ran"; . "$h.ran"; }
  cat "$T/quota/$slot" 2>/dev/null || cat "$T/quota/default"
  exit 0
fi
. "$T/call"
STUB
chmod +x "$T/stub/agy"
export AGYSWAP_AGY="$T/stub/agy"

call() { cat > "$T/call"; }                # script of the next calls
hook() { cat > "$T/hook-$1"; }             # runs once while /quota of a slot is read
quota() { # quota <slot|default> "G|5 hours|<pct>|<seconds to reset or text>"...
  local s=$1; shift
  python3 - "$@" > "$T/quota/$s" <<'PY'
import json, sys, time
rows = []
for a in sys.argv[1:]:
    b, w, pct, reset = a.split("|")
    try:
        reset = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() + int(reset)))
    except ValueError:
        pass
    rows.append("\t".join([{"G": "Gemini Models", "C": "Claude and GPT models"}[b], w, pct + "%", reset]))
print(json.dumps({"response": "\n".join(rows)}))
PY
}
wall() { printf '%s\n2020-01-01T00:00:00Z test wall\n' "$(( $(date +%s) + $2 ))" > "$STATE/$1"; touch -t 202001010000 "$STATE/$1"; }
auth() { mkdir -p "$1/.gemini/antigravity-cli"; echo state > "$1/.gemini/antigravity-cli/jetski_state.pbtxt"; }
fresh() { # fresh <number of slots>: empty state for the next case
  local n
  AGYSWAP_DIR=$(mktemp -d "$T/dir.XXXXXX"); export AGYSWAP_DIR
  STATE="$AGYSWAP_DIR/state"; export STATE
  mkdir -p "$STATE"
  rm -rf "$T/quota"; mkdir -p "$T/quota"; : > "$T/calls"
  for ((n=1; n<=$1; n++)); do auth "$AGYSWAP_DIR/slots/slot$n"; done
  quota default "G|5 hours|80|3600" "G|Weekly|80|432000" "C|5 hours|80|3600" "C|Weekly|80|432000"
  echo 'echo "ran on $slot args=$*"' | call
}
probe() { "$PROBE" > "$T/probe.log" 2>&1; }
exists() { if [ -e "$1" ]; then echo yes; else echo no; fi; }

echo "1. an interactive call keeps its terminal"
fresh 1
echo 'if [ -t 0 ] && [ -t 1 ] && [ -t 2 ]; then echo IS-A-TTY; else echo NO-TTY; fi; exit 7' | call
out=$(python3 - <<'PY'
import os, pty, sys
pid, fd = pty.fork()
if pid == 0:
    os.execv(os.environ["SWAP"], [os.environ["SWAP"], "hello"])
data = b""
while True:
    try:
        b = os.read(fd, 4096)
    except OSError:
        break
    if not b:
        break
    data += b
_, st = os.waitpid(pid, 0)
print(data.decode().strip(), os.WEXITSTATUS(st))
PY
)
check "the CLI sees the terminal, exit code kept" "$out" "IS-A-TTY 7"
echo 'cat; exit 3' | call
out=$(echo piped | "$SWAP" x; echo $?)
check "without one, stdin and the exit code pass through" "$out" "piped
3"

echo "2. a spent window without a readable reset"
fresh 1
quota slot1 "G|5 hours|0|-" "G|Weekly|50|432000"
wall wall-1 7200; probe
near "keeps the standing wall" "$STATE/wall-1" 7200
rm -f "$STATE/wall-1"; probe
near "sets a fallback wall when there is none" "$STATE/wall-1" 18720
quota slot1 "G|5 hours|0|-" "G|Weekly|0|432000"; probe
near "a known later reset extends the fallback" "$STATE/wall-1" 432120
quota slot1 "G|5 hours|0|7200" "G|Weekly|50|432000"; probe
near "a complete newer reading corrects the wall" "$STATE/wall-1" 7320

echo "3. two spent windows: the later reset counts"
fresh 1
quota slot1 "G|5 hours|0|3600" "G|Weekly|0|432000"; probe
near "wall ends with the weekly window" "$STATE/wall-1" 432120

echo "4. a hard wall is never bypassed or shortened by a guess"
fresh 2
wall wall-1 432000; wall wall-2 7200
out=$("$SWAP" hello 2>&1); rc=$?
check "all walled: refused" "$(( rc != 0 )) $(wc -l < "$T/calls" | tr -d ' ')" "1 0"
case "$out" in *"out of Gemini quota"*"slot2 until"*"(1h59m)"*|*"out of Gemini quota"*"slot2 until"*"(2h00m)"*) ok "the message names the nearest reset" ;; *) bad "unclear message: $out" ;; esac
out=$("$SWAP" --model claude-x hello 2>&1)
case "$out" in "ran on"*) ok "the other basket still runs" ;; *) bad "Claude call refused: $out" ;; esac
rm -f "$STATE"/wall-*; wall wall-pace-1 7200; wall wall-pace-2 7200
out=$("$SWAP" hello 2>&1)
case "$out" in "ran on"*) ok "all paced out: still runs" ;; *) bad "pace wall refused the call: $out" ;; esac
fresh 1
call <<'CALL'
printf '%s\nset by the prober during the call\n' "$(( $(date +%s) + 432000 ))" > "$STATE/wall-1"
echo '{"error":"RESOURCE_EXHAUSTED: quota exceeded"}' >&2; exit 1
CALL
"$SWAP" hello >/dev/null 2>&1
near "a failed call keeps the known later reset" "$STATE/wall-1" 432000

echo "5. one odd /quota reply does not stop the other accounts"
for reply in '{"response": null, "error": "x"}' '[1, 2]' 'not json' '"text"' '{"response": 5}' '{"response": "Gemini Models\tWeekly\tnan%\t-"}'; do
  fresh 2
  printf '%s\n' "$reply" > "$T/quota/slot1"
  quota slot2 "G|5 hours|0|3600" "G|Weekly|60|432000"; probe
  check "$reply" "$(exists "$STATE/wall-2") $(exists "$STATE/quota.json") $(exists "$STATE/daily.json") $(exists "$STATE/wall-1")" "yes yes yes no"
done

echo "6. the prober never takes the wrapper for the real CLI"
if [ -x /usr/local/bin/agy ] || [ -x /opt/homebrew/bin/agy ]; then
  echo "  skip - this machine has a real agy in a fallback directory"
else
  fresh 2
  mkdir -p "$T/copy"; cp "$SWAP" "$PROBE" "$T/copy/"
  sed "s|^SRC=.*|SRC='$T/copy'|" "$ROOT/install.sh" > "$T/install.sh"
  mkdir -p "$T/home"
  env -u AGYSWAP_AGY HOME="$T/home" PREFIX="$T/home/.local" PATH=/usr/bin:/bin bash "$T/install.sh" --as-agy >/dev/null 2>&1
  check "installed with --as-agy" "$(exists "$T/home/.local/bin/agy")" yes
  out=$(env -u AGYSWAP_AGY HOME="$T/home" PATH=/usr/bin:/bin "$T/home/.local/bin/agyswap-probe" 2>&1); rc=$?
  case "$rc $out" in "2 "*"real agy binary not found"*) ok "cron PATH: wrapper in the fallback list refused" ;; *) bad "wrapper taken for the CLI (exit $rc: $out)" ;; esac
  mkdir -p "$T/links"; ln -s "$T/home/.local/bin/agy" "$T/links/hop"; ln -s "$T/links/hop" "$T/links/agy"
  out=$(env -u AGYSWAP_AGY HOME="$T/home" PATH="$T/links:/usr/bin:/bin" "$PROBE" 2>&1); rc=$?
  case "$rc $out" in "2 "*"real agy binary not found"*) ok "a chain of symlinks to another copy refused" ;; *) bad "symlinked wrapper taken for the CLI (exit $rc: $out)" ;; esac
  mkdir -p "$T/same"; cp "$SWAP" "$PROBE" "$T/stub/agy" "$T/same/"
  env -u AGYSWAP_AGY HOME="$T/home" PATH="$T/same:/usr/bin:/bin" "$T/same/agyswap-probe" >/dev/null 2>&1
  check "a real agy next to agyswap is used" "$(grep -c /quota "$T/calls")" 2
fi

echo "7. races on wall files"
fresh 1
echo 'echo "{\"error\":\"quota exceeded\"}" >&2; exit 1' | call
hook slot1 <<'HOOK'
"$SWAP" hello >/dev/null 2>&1
HOOK
probe
check "a: an old healthy reading keeps the wall of a newer failed call" "$(exists "$STATE/wall-1")" yes
probe
check "a: the next reading clears it" "$(exists "$STATE/wall-1")" no
fresh 1
quota slot1 "G|5 hours|0|3600" "G|Weekly|0|432000"
hook slot1 <<'HOOK'
sleep 0.1
"$PROBE" >/dev/null 2>&1
printf '%s' '{"response":"Gemini Models\t5 hours\t50%\t-\nGemini Models\tWeekly\t50%\t-"}' > "$T/quota/slot1"
HOOK
probe
check "a: the older of two overlapping probes keeps the newer wall" "$(exists "$STATE/wall-1")" yes
fresh 1
echo 'echo "{\"error\":\"quota exceeded\"}" >&2; exit 1' | call
wall wall-1 -100; ln "$STATE/wall-1" "$T/before-call"; cp "$T/before-call" "$T/before-call.copy"
"$SWAP" hello >/dev/null 2>&1
cmp -s "$T/before-call" "$T/before-call.copy" && ok "b: the wrapper replaces the file, never truncates it" || bad "b: the wrapper wrote in place"
quota slot1 "G|5 hours|0|3600" "G|Weekly|0|432000"
wall wall-1 -100; ln "$STATE/wall-1" "$T/before-probe"; cp "$T/before-probe" "$T/before-probe.copy"
probe
cmp -s "$T/before-probe" "$T/before-probe.copy" && ok "b: the prober replaces the file, never truncates it" || bad "b: the prober wrote in place"
fresh 2
hook slot2 <<'HOOK'
python3 - <<'PY'
import json, os
p = os.environ["STATE"] + "/daily.json"
d = json.load(open(p)) if os.path.exists(p) else {}
d["slot7"] = {"date": "2020-01-01", "weekly_start_pct": 1}
json.dump(d, open(p, "w"))
PY
HOOK
probe
check "c: an entry of an overlapping probe survives in daily.json" \
  "$(python3 -c 'import json, os; print(*sorted(json.load(open(os.environ["STATE"] + "/daily.json"))))')" "slot1 slot2 slot7"
fresh 1
quota slot1 "G|5 hours|0|3600" "G|Weekly|0|432000"
out=$(python3 - <<'PY'
import fcntl, os, subprocess, time
state = os.environ["STATE"]
with open(state + "/state.lock", "a") as f:
    fcntl.flock(f, fcntl.LOCK_EX)
    p = subprocess.Popen([os.environ["PROBE"]], stdout=subprocess.DEVNULL)
    time.sleep(1.5)
    held = sorted(set(os.listdir(state)) & {"wall-1", "daily.json"})
p.wait()
print(held, sorted(set(os.listdir(state)) & {"wall-1", "daily.json"}))
PY
)
check "c: walls and daily.json are written under the lock" "$out" "[] ['daily.json', 'wall-1']"

echo "8. output is complete at exit and an error on stdout is seen"
fresh 1
mkdir -p "$T/slowtee"
cat > "$T/slowtee/tee" <<TEE
#!/usr/bin/env bash
data=\$(cat)
case "\$data" in *RESOURCE*) sleep 0.7 ;; esac
printf '%s\n' "\$data" | $(command -v tee) "\$@"
TEE
chmod +x "$T/slowtee/tee"
echo 'echo "{\"error\":\"RESOURCE_EXHAUSTED\"}"; exit 1' | call
PATH="$T/slowtee:$PATH" "$SWAP" hello > "$T/out" 2>/dev/null
check "stdout delivered before the wrapper exits" "$(cat "$T/out")" '{"error":"RESOURCE_EXHAUSTED"}'
check "error on stdout walls the account" "$(exists "$STATE/wall-1")" yes

echo "9. signals reach the CLI and no temp file stays"
for sig in TERM INT HUP; do
  fresh 1; mkdir -p "$T/tmp-$sig"
  echo 'echo started; echo $$ > "$T/pid"; exec sleep 20' | call
  rm -f "$T/pid"
  out=$(SIG=$sig TMPDIR="$T/tmp-$sig" python3 - <<'PY'
import os, signal, subprocess, time
sig = getattr(signal, "SIG" + os.environ["SIG"])
signal.signal(signal.SIGINT, signal.default_int_handler)
p = subprocess.Popen([os.environ["SWAP"], "hello"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
pidfile = os.environ["T"] + "/pid"
for _ in range(100):
    if os.path.exists(pidfile) and os.path.getsize(pidfile):
        break
    time.sleep(0.05)
time.sleep(0.2)
pid = int(open(pidfile).read())
p.send_signal(sig)
try:
    rc = p.wait(5)
except subprocess.TimeoutExpired:
    rc = "timeout"
time.sleep(0.2)
try:
    os.kill(pid, 0)
    child = "alive"
    os.kill(pid, 9)
except OSError:
    child = "gone"
print("signalled" if rc in (128 + sig, -sig) else rc, child, len(os.listdir(os.environ["TMPDIR"])))
PY
)
  check "$sig" "$out" "signalled gone 0"
done
fresh 1; mkdir -p "$T/tmp-orphan"
echo 'sleep 8 & echo $$ > "$T/pid"; exec sleep 8' | call
out=$(TMPDIR="$T/tmp-orphan" python3 - <<'PY'
import os, subprocess, time
p = subprocess.Popen([os.environ["SWAP"], "hello"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
time.sleep(1)
t = time.time()
p.terminate()
p.wait()
print("fast" if time.time() - t < 5 else "slow", len(os.listdir(os.environ["TMPDIR"])))
PY
)
check "a tool that outlives the CLI does not hold a cancelled call" "$out" "fast 0"

echo "10. the Claude basket does not need the Gemini rows"
fresh 1
quota slot1 "C|Weekly|0|432000"; probe
near "Claude wall set" "$STATE/wall-cg-1" 432120
check "Gemini left alone, slot in quota.json" "$(exists "$STATE/wall-1") $(grep -c slot1 "$STATE/quota.json")" "no 1"

echo "11. pacing on the day of a weekly refill"
fresh 1
for p in 5 100 20; do quota slot1 "G|Weekly|$p|432000"; probe; done
check "5% -> 100% -> 20% is paced out" "$(exists "$STATE/wall-pace-1")" yes
wall wall-pace-1 7200; AGYSWAP_DAILY_BUDGET_PCT=0 probe
check "budget 0 clears the pace wall" "$(exists "$STATE/wall-pace-1")" no
rm -f "$STATE/daily.json"
for p in 80 60 100; do quota slot1 "G|Weekly|$p|432000"; probe; done
check "a refill ends the pace wall" "$(exists "$STATE/wall-pace-1")" no

echo "12. reset times"
reset_case() { # reset_case <text> <seconds>
  fresh 1
  printf 'printf "%%s\\n" %q >&2; exit 1\n' "{\"error\":\"RESOURCE_EXHAUSTED: quota, $1\"}" | call
  "$SWAP" hello >/dev/null 2>&1
  near "$1" "$STATE/wall-1" "$(( $2 + 120 ))"
}
at() { python3 -c 'import sys, time; print(time.strftime(sys.argv[2], (time.gmtime if "Z" in sys.argv[2] or "UTC" in sys.argv[2] else time.localtime)(time.time() + int(sys.argv[1]))))' "$1" "$2"; }
reset_case "resets in 3 days" 259200
reset_case "resets in 2h." 7200
reset_case "resets in 2h30m" 9000
reset_case "Your quota will reset after 167h32m41s." 603161
reset_case "resets in 1 day, 3 hours and 5 minutes" 97500
reset_case "resets in 45 min" 2700
reset_case "resets in 1.5 hours" 5400
reset_case "resets in 90 seconds" 90
reset_case "resets in 2 fortnights" 18600
reset_case "resets at $(at 7200 %Y-%m-%dT%H:%M:%SZ)" 7200
reset_case "resets at $(at 7200 '%Y-%m-%d %H:%M:%S UTC')" 7200
reset_case "resets at $(at 7200 %H:%M:%S)" 7200
reset_case "resets $(at 7200 %I:%M:%S%p)." 7200
reset_case "resets at $(at -3600 '%H:%M:%S UTC')" 82800
reset_case "resets at 2020-01-01T00:00:00Z" 18600

echo "13. what counts as a quota error"
error_case() { # error_case <name> <yes|no> <exit code> <stdout> <stderr>
  fresh 1
  printf 'printf %%s %q; printf %%s %q >&2; exit %s\n' "$4" "$5" "$3" | call
  "$SWAP" hello >/dev/null 2>&1
  check "$1" "$(exists "$STATE/wall-1")" "$2"
}
error_case "exit 0, answer quoting an error: no wall" no 0 'The API returns {"error": "429 rate limit"} then.' ''
error_case "exit 0, error object on a line of an answer: no wall" no 0 $'Example:\n{"error": "429 rate limit"}\nDone.' ''
error_case "exit 0, JSON envelope with an answer: no wall" no 0 '{"response":"see {\"error\": \"429\"}","error":null}' ''
error_case "exit 0, the whole output is the error object: wall" yes 0 '{"error":{"code":429,"status":"RESOURCE_EXHAUSTED"}}' ''
error_case "exit 1, plain error on stderr: wall" yes 1 '' 'Error: RESOURCE_EXHAUSTED quota'
error_case "exit 1, error object: wall" yes 1 '{"error":{"code":429,"status":"RESOURCE_EXHAUSTED"}}' ''
error_case "exit 1, pretty-printed object on stderr: wall" yes 1 '' $'agy: {\n  "error": {\n    "code": 429\n  }\n}\n'
error_case "exit 1, other error after an answer about quotas: no wall" no 1 'Error handling: a rate limit or quota error means 429.' 'Error: network unreachable'
error_case "exit 1, disk quota: no wall" no 1 '' 'Error: disk quota exceeded'

echo "14. nested calls rotate"
fresh 3
mkdir -p "$T/shim"; ln -sf "$SWAP" "$T/shim/agy"
echo 'if [ "$1" = outer ]; then for i in 1 2 3; do "$T/shim/agy" inner; done; else echo "$slot"; fi' | call
out=$( d=$AGYSWAP_DIR; unset AGYSWAP_DIR; mkdir -p "$T/nest"; ln -s "$d" "$T/nest/.agyswap"; HOME="$T/nest" "$SWAP" outer | sort | tr '\n' ' ')
check "three inner calls, three accounts" "$out" "slot1 slot2 slot3 "
check "no stray state inside a slot" "$(ls -d "$AGYSWAP_DIR"/slots/slot*/.agyswap 2>/dev/null)" ""

echo "15. called as agy every argument goes to the real CLI"
fresh 1
echo 'echo "real: $*"' | call
for a in list ls status login unwall probe which version --version "run -- x" help -h --help; do
  # shellcheck disable=SC2086
  check "agy $a" "$("$T/shim/agy" $a 2>&1)" "real: $a"
done
case "$("$SWAP" --version)" in "agyswap "*) ok "agyswap keeps its own commands" ;; *) bad "agyswap --version" ;; esac

echo "16. a pinned slot is used or refused"
fresh 2
wall wall-1 7200
out=$(AGYSWAP_SLOT=1 "$SWAP" hello 2>&1); rc=$?
case "$rc $out" in "2 "*slot1*"out of Gemini quota"*) ok "walled pin refused" ;; *) bad "walled pin (exit $rc: $out)" ;; esac
out=$(AGYSWAP_SLOT=9 "$SWAP" hello 2>&1); rc=$?
case "$rc $out" in "2 "*"no authenticated slot9"*) ok "missing pin refused" ;; *) bad "missing pin (exit $rc: $out)" ;; esac
check "a live pin is used" "$(AGYSWAP_SLOT=slot2 "$SWAP" hello)" "ran on slot2 args=hello"

echo "17. without flock, date -d and readlink -f (macOS)"
fresh 3
mkdir -p "$T/mac"
ln -s /usr/bin/* "$T/mac/" 2>/dev/null; ln -s /bin/* "$T/mac/" 2>/dev/null
rm -f "$T/mac/flock" "$T/mac/date" "$T/mac/readlink" "$T/mac/python3"
printf '#!/bin/sh\nexec %s "$@"\n' "$(python3 -c 'import sys; print(sys.executable)')" > "$T/mac/python3"
cat > "$T/mac/date" <<DATE
#!/bin/sh
for a in "\$@"; do case "\$a" in -d*|-r*) echo "date: usage" >&2; exit 1 ;; esac; done
exec $(command -v date) "\$@"
DATE
printf '#!/bin/sh\n[ "$1" = -f ] && { echo "readlink: illegal option -- f" >&2; exit 1; }\nexec %s "$@"\n' "$(command -v readlink)" > "$T/mac/readlink"
chmod +x "$T/mac/python3" "$T/mac/date" "$T/mac/readlink"
mac() { PATH="$T/mac" "$@"; }
echo 'echo "$slot"' | call
out=$(for i in 1 2 3; do mac "$SWAP" hello 2>/dev/null; done | sort | tr '\n' ' ')
check "three calls hit three accounts" "$out" "slot1 slot2 slot3 "
out=$(for i in 1 2 3 4 5 6 7 8 9; do mac "$SWAP" hello 2>/dev/null & done | sort | uniq -c | awk '{printf "%s ", $1}')
check "nine parallel calls spread evenly" "$out" "3 3 3 "
mac "$PROBE" >/dev/null 2>&1; wall wall-1 7200
out=$(mac "$SWAP" list 2>&1)
case "$out" in *usage*|*Traceback*) bad "list: $out" ;; *"UTC (2h00m)"*"last probe: 20"*|*"UTC (1h59m)"*"last probe: 20"*) ok "list shows the times" ;; *) bad "list: $out" ;; esac
rm -f "$STATE"/wall-*
echo "echo '{\"error\":\"quota exceeded, resets at $(at 7200 %I:%M%p)\"}' >&2; exit 1" | call
AGYSWAP_SLOT=2 mac "$SWAP" hello >/dev/null 2>&1
near "a clock time is read without GNU date" "$STATE/wall-2" 7260
check "an agy symlink finds the real CLI, not itself" \
  "$(env -u AGYSWAP_AGY PATH="$T/shim:$T/stub:$T/mac" "$SWAP" which 2>/dev/null | head -n1)" "real agy: $T/stub/agy"

echo "18. a background child of the CLI does not hold the call"
fresh 1; mkdir -p "$T/tmp-bg"
echo '( sleep 4; echo late; echo late-err >&2 ) & echo "done"; exit 7' | call
cat > "$T/bg.py" <<'PY'
import os, signal, subprocess, sys, time
signal.signal(signal.SIGINT, signal.default_int_handler)
name = sys.argv[1]
t = os.environ["T"]
out, err = t + "/bg-out-" + name, t + "/bg-err-" + name
def text(path):
    return " ".join(open(path).read().split())
def until(seconds, test):
    end = time.time() + seconds
    while not test() and time.time() < end:
        time.sleep(0.05)
with open(out, "w") as o, open(err, "w") as e:
    p = subprocess.Popen([os.environ["SWAP"], "hello"], stdout=o, stderr=e)
until(5, lambda: text(out) == "done")
limit, want = 3, 7
if name != "none":
    time.sleep(0.5)
    sig = getattr(signal, "SIG" + name)
    limit, want = 1, 128 + sig
    p.send_signal(sig)
try:
    rc = p.wait(limit)
    rc = "code-kept" if rc == want else rc
except subprocess.TimeoutExpired:
    rc = "hangs"
left = len(os.listdir(os.environ["TMPDIR"]))
p.wait()
until(8, lambda: "late" in text(out) and "late" in text(err))
print(rc, left, text(out), text(err))
PY
check "the exit code comes back, late output still arrives" "$(TMPDIR="$T/tmp-bg" python3 "$T/bg.py" none)" "code-kept 0 done late late-err"
for sig in TERM INT HUP; do
  check "$sig during the wait ends the wrapper at once" "$(TMPDIR="$T/tmp-bg" python3 "$T/bg.py" $sig)" "code-kept 0 done late late-err"
done

echo "19. overlapping probes that finish in reverse order"
fresh 1
wall wall-1 7200; wall wall-cg-1 7200
quota old "G|5 hours|0|3600" "G|Weekly|10|432000" "C|Weekly|0|432000"
hook slot1 <<'HOOK'
"$PROBE" >/dev/null 2>&1
ls "$STATE" | grep -c '^wall-' > "$T/after-newer"
mv "$T/quota/old" "$T/quota/slot1"
HOOK
probe
check "the newer reading cleared both walls" "$(tr -d ' ' < "$T/after-newer")" 0
check "the older one puts back no wall and no pace wall" \
  "$(exists "$STATE/wall-1") $(exists "$STATE/wall-cg-1") $(exists "$STATE/wall-pace-1")" "no no no"
probe
check "the next reading counts again" \
  "$(exists "$STATE/wall-1") $(exists "$STATE/wall-cg-1") $(exists "$STATE/wall-pace-1")" "yes yes yes"
fresh 1
echo 'echo "{\"error\":\"quota exceeded\"}" >&2; exit 1' | call
hook slot1 <<'HOOK'
"$PROBE" >/dev/null 2>&1
"$SWAP" hello >/dev/null 2>&1
HOOK
probe
check "a wall from a live call after the reading began wins" "$(exists "$STATE/wall-1")" yes

echo "20. an incomplete reading sets a wall but never clears one"
fresh 1
wall wall-1 432000; wall wall-cg-1 7200
quota slot1 "G|5 hours|80|3600" "G|Weekly|N/A|-" "C|Weekly|80|432000"; probe
near "healthy 5-hour window, unreadable weekly one: wall kept" "$STATE/wall-1" 432000
check "the other, complete basket is cleared" "$(exists "$STATE/wall-cg-1")" no
wall wall-1 432000
printf '%s\n' '{"response":"Gemini Models\t5 hours\t80%\t-\nGemini Models\tWeekly"}' > "$T/quota/slot1"; probe
near "a line cut short: wall kept" "$STATE/wall-1" 432000
wall wall-1 432000
quota slot1 "G|5 hours|0|3600" "G|Weekly|N/A|-"; probe
near "a spent 5-hour window does not shorten the wall" "$STATE/wall-1" 432000
rm -f "$STATE/wall-1"; probe
near "it sets a wall when there is none" "$STATE/wall-1" 3720
quota slot1 "G|5 hours|80|3600" "G|Weekly|80|432000"; probe
check "a complete reading clears it" "$(exists "$STATE/wall-1")" no
wall wall-pace-1 7200
quota slot1 "G|5 hours|N/A|-" "G|Weekly|80|432000"; probe
check "the pace wall is kept too" "$(exists "$STATE/wall-pace-1")" yes

echo "21. a signal to the prober ends agy and its process group"
cat > "$T/probe-sig.py" <<'PY'
import os, signal, subprocess, sys, time
signal.signal(signal.SIGINT, signal.default_int_handler)
sig = getattr(signal, "SIG" + sys.argv[1])
pids = os.environ["T"] + "/probe-pids"
p = subprocess.Popen([os.environ["PROBE"]], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
for _ in range(100):
    if os.path.exists(pids) and len(open(pids).read().split()) == 2:
        break
    time.sleep(0.05)
p.send_signal(sig)
try:
    rc = p.wait(5)
except subprocess.TimeoutExpired:
    rc = "timeout"
    p.kill()
time.sleep(0.3)
alive = 0
for pid in open(pids).read().split():
    stat = subprocess.run(["ps", "-o", "stat=", "-p", pid], capture_output=True, text=True).stdout.strip()
    if stat and not stat.startswith("Z"):
        alive += 1
        os.kill(int(pid), 9)
print("128+n" if rc == 128 + sig else rc, alive)
PY
for sig in TERM INT HUP; do
  fresh 1; rm -f "$T/probe-pids"
  hook slot1 <<'HOOK'
sleep 20 & echo "$$ $!" > "$T/probe-pids"; wait
HOOK
  check "$sig" "$(python3 "$T/probe-sig.py" $sig)" "128+n 0"
done
fresh 1
echo 'sleep 20 & echo $! > "$T/grandchild"; wait' | hook slot1
AGYSWAP_PROBE_TIMEOUT=1 probe; sleep 0.3
case "$(ps -o stat= -p "$(cat "$T/grandchild")")" in ""|Z*) out=gone ;; *) out=alive ;; esac
check "a timeout ends the whole group too" "$out" gone

echo "22. a cut output is never the whole answer"
pad=$(printf '%25000s' '')
error_case "exit 0, long answer with a JSON error as its tail: no wall" no 0 "A good answer.$pad"'{"error":"429 rate limit"}' ''
error_case "exit 0, the same on stderr: no wall" no 0 '' "Notes.$pad"'{"error":"429 rate limit"}'
error_case "exit 1, long output with a JSON error line at its end: wall" yes 1 "Text.$pad"$'\n{"error":"429 rate limit"}' ''

echo "23. install.sh --as-agy"
setup() { env -u AGYSWAP_AGY AGYSWAP_DIR="$T/inst-state" HOME="$T/inst-home" PREFIX="$1" PATH="$2" bash "$ROOT/install.sh" --as-agy 2>&1; }
mkdir -p "$T/inst-home" "$T/opt/bin"
if [ -x /usr/local/bin/agy ] || [ -x /opt/homebrew/bin/agy ]; then
  echo "  skip - this machine has a real agy in a fallback directory"
else
  out=$(setup "$T/none" /usr/bin:/bin); rc=$?
  case "$rc $out" in "0 "*"warning: real agy binary not found"*) ok "warns when there is no real CLI" ;; *) bad "no warning (exit $rc: $out)" ;; esac
fi
for path in /usr/bin:/bin "$T/stub:/usr/bin:/bin"; do
  echo "the real one" > "$T/opt/bin/agy"; chmod +x "$T/opt/bin/agy"
  out=$(setup "$T/opt" "$path"); rc=$?
  case "$rc $(cat "$T/opt/bin/agy") $out" in "1 the real one "*"error:"*"$T/opt/bin/agy"*) ok "refuses to overwrite a real agy outside PATH" ;; *) bad "real agy overwritten (exit $rc: $out)" ;; esac
  rm -f "$T/opt/bin/agy"
done
setup "$T/opt" "$T/stub:/usr/bin:/bin" >/dev/null; out=$(setup "$T/opt" "$T/stub:/usr/bin:/bin"); rc=$?
check "installs again over its own link" "$rc $(readlink "$T/opt/bin/agy")" "0 $T/opt/bin/agyswap"

echo
if [ "$fails" = 0 ]; then echo "all checks passed"; else echo "$fails check(s) failed"; fi
exit $(( fails > 0 ))
