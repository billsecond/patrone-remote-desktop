#!/bin/bash
# Runs patrone-remote-desktop's tests (make check). Needs no root and no real
# password: the plugin talks to a stand-in helper, and the helper is only
# given sign-ins it must refuse.
#
#   tests/run.sh PLUGIN.so TEST-PLUGIN AUTH-HELPER
set -euo pipefail

plugin=$1
test_plugin=$2
auth=$3
here=$(dirname "$0")
socket=/tmp/patrone-rd-test.sock
failures=0

python3 "$here/fake-auth.py" "$socket" &
helper=$!
trap 'kill $helper 2> /dev/null || true; rm -f "$socket"' EXIT
for _ in $(seq 50); do
    [[ -S $socket ]] && break
    sleep 0.1
done

"$test_plugin" "$plugin" || failures=$((failures + 1))
kill $helper
wait $helper 2> /dev/null || true
rm -f "$socket"
"$test_plugin" "$plugin" unreachable || failures=$((failures + 1))

# The sign-in helper must refuse these before or at PAM
helper_refuses() {
    local test=$1 answer
    answer=$(printf '%b' "$2" | "$auth" 2> /dev/null || true)
    if [[ $answer == denied ]]; then
        echo "ok   helper: $test"
    else
        echo "FAIL helper: $test (answered \"$answer\")"
        failures=$((failures + 1))
    fi
}
helper_refuses "malformed request" 'alice'
helper_refuses "unusual account name" '../etc\0secret\0192.0.2.7\0'
helper_refuses "account name too long" "$(printf 'a%.0s' $(seq 40))\\0secret\\0192.0.2.7\\0"
helper_refuses "unknown account" 'nosuch-patrone-user\0secret\0192.0.2.7\0'
answer=$(printf 'nosuch-patrone-user\0secret\0vmconnect\0' | "$auth" --vmconnect 2> /dev/null || true)
if [[ $answer == denied ]]; then
    echo "ok   helper: Hyper-V's console refuses an unknown account"
else
    echo "FAIL helper: Hyper-V's console and an unknown account (answered \"$answer\")"
    failures=$((failures + 1))
fi

# --screen-sign-in acts only as root, for the login screen's services: here
# (not root) it must do nothing, quietly, and never fail the sign-in.
answer=$(PAM_SERVICE=gdm-password PAM_USER=$(id -un) "$auth" --screen-sign-in 2>&1)
if [[ $? == 0 && -z $answer ]]; then
    echo "ok   helper: screen sign-in does nothing without root"
else
    echo "FAIL helper: screen sign-in without root (answered \"$answer\")"
    failures=$((failures + 1))
fi

# --console takes the account from the socket, so without one it must refuse.
answer=$("$auth" --console < /dev/null 2> /dev/null || true)
if [[ $answer == denied ]]; then
    echo "ok   helper: console request without a socket"
else
    echo "FAIL helper: console request without a socket (answered \"$answer\")"
    failures=$((failures + 1))
fi

# --confirm (Settings' password check) acts only as root: here it must refuse
# without asking PAM.
answer=$(printf secret | "$auth" --confirm "$(id -un)" 2> /dev/null || true)
if [[ $answer == denied ]]; then
    echo "ok   helper: Settings' password check refuses without root"
else
    echo "FAIL helper: Settings' password check without root (answered \"$answer\")"
    failures=$((failures + 1))
fi

# Settings' helper runs only through pkexec, and every polkit action for it
# names it and one of its commands.
if ! "$here/../libexec/settings" status > /dev/null 2>&1; then
    echo "ok   settings: refuses without pkexec"
else
    echo "FAIL settings: ran without pkexec"
    failures=$((failures + 1))
fi
if python3 - "$here/../data/org.patrone.remote-desktop.policy" << 'EOF'; then
import sys
import xml.etree.ElementTree as tree

helper = "/usr/libexec/patrone-remote-desktop/settings"
commands = set()
for action in tree.parse(sys.argv[1]).getroot().iter("action"):
    notes = {a.get("key"): a.text for a in action.iter("annotate")}
    assert notes["org.freedesktop.policykit.exec.path"] == helper, action.get("id")
    commands.add(notes["org.freedesktop.policykit.exec.argv1"])
    defaults = action.find("defaults")
    # Patrone's desktops have no seat: "any" must allow what "active" does
    assert len({d.text for d in defaults}) == 1, action.get("id")
assert commands == {"status", "enable", "disable", "password"}, commands
EOF
    echo "ok   settings: polkit actions"
else
    echo "FAIL settings: polkit actions"
    failures=$((failures + 1))
fi

# --remember keeps an account's NT hash in the SAM file NLA checks, read back
# here as FreeRDP's NTLM reads it. A test build: it writes a file in /tmp, and
# needs neither root nor the remote-desktop group.
expect() {
    local test=$1
    shift
    if "$@"; then
        echo "ok   remember: $test"
    else
        echo "FAIL remember: $test"
        failures=$((failures + 1))
    fi
}
remember=$(dirname "$test_plugin")/auth-remember-test
read_sam=$(dirname "$test_plugin")/test-sam
sam=/tmp/patrone-rd-test.sam
me=$(id -un)
if (($(id -u) >= 1000)); then
    printf 'someone:::00000000000000000000000000000000:\n' > "$sam"
    printf '%s' password | PAM_USER=$me "$remember" --remember
    expect "the NT hash of \"password\"" \
        "$read_sam" "$sam" "$me" "" 8846F7EAEE8FB117AD06BDD830B7586C
    expect "found when the client sends a domain" \
        "$read_sam" "$sam" "$me" SOME-PC 8846F7EAEE8FB117AD06BDD830B7586C
    printf '%s' Password1 | PAM_USER=$me "$remember" --remember
    expect "a new password replaces it" \
        "$read_sam" "$sam" "$me" "" 64F12CDDAA88057E06A81B54E73B949B
    expect "one entry per account" test "$(grep -c "^$me:" "$sam")" = 1
    expect "other accounts' entries kept" \
        "$read_sam" "$sam" someone "" 00000000000000000000000000000000
    expect "readable by its owner only (no proxy group here)" \
        test "$(stat -c %a "$sam")" = 600
    rm -f "$sam" "$sam.lock"
else
    echo "skip remember: needs an account with UID 1000 or above"
fi

# How the machine's own screen shows a desktop: an administrator's choice
# first, then native on a real computer and the viewer in a virtual machine
screen_mode() {
    local test=$1 wanted=$2 choice=$3 detect=$4 got file
    file=$(mktemp)
    printf '%s' "$choice" > "$file"
    got=$(PATRONE_SCREEN_MODE_FILE=$file PATRONE_DETECT_VIRT=$detect "$here/../libexec/screen-mode")
    rm -f "$file"
    if [[ $got == "$wanted" ]]; then
        echo "ok   screen: $test"
    else
        echo "FAIL screen: $test (said \"$got\")"
        failures=$((failures + 1))
    fi
}
screen_mode "a real computer runs the desktop on its screen" native "" false
screen_mode "a virtual machine shows it through the viewer" viewer "" true
screen_mode "an administrator's choice of the viewer" viewer "viewer
" false
screen_mode "an administrator's choice of the screen itself" native native true
screen_mode "a choice it doesn't know is no choice" native "sideways" false

# The guard and the screen agent, which hold a real computer's screen while
# a Remote Desktop client has its desktop: the parts that need no machine
python3 "$here/screen-test.py" "$here/../libexec" || failures=$((failures + 1))

# The login-screen extension, under plain gjs with GNOME Shell's modules
# stood in for
if command -v gjs > /dev/null; then
    extension_test=$(mktemp --suffix=.js)
    {
        cat "$here/login-screen-stubs.js"
        sed -e '/^import /d' -e 's/^export default class/class/' \
            "$here/../login-screen/patrone-login@patroneos.com/extension.js"
        cat "$here/login-screen-test.js"
    } > "$extension_test"
    gjs -m "$extension_test" 2>&1 | grep -v "^Gjs-Message" || failures=$((failures + 1))
    rm -f "$extension_test"

    # The polkit rule for Patrone's desktops, with polkit stood in for
    gjs -m "$here/polkit-rule-test.js" "$here/../data/patrone-desktops.rules" ||
        failures=$((failures + 1))
else
    echo "skip login screen and polkit rule: gjs isn't installed"
fi

# The proxy must be able to read the shipped configs (it once wasn't: FreeRDP
# rejects "#" comments). It stops at the certificates, which don't exist here.
config_parses() {
    local log
    log=$(timeout 5 freerdp-proxy "$here/../data/$1" 2>&1 || true)
    if [[ $log == *"failed to parse"* ]]; then
        echo "FAIL proxy: reads data/$1"
        failures=$((failures + 1))
    else
        echo "ok   proxy: reads data/$1"
    fi
}
if command -v freerdp-proxy > /dev/null; then
    config_parses proxy.ini
    config_parses vmconnect.ini
else
    echo "skip proxy: freerdp-proxy isn't installed"
fi

# Hyper-V's enhanced session, end to end, with stand-ins for Hyper-V's host
# (a client with no username or password, as VMConnect connects), the
# sign-in helper and the account's desktop (NLA with the secret): the proxy
# shows the login screen, which refuses a wrong password, takes the right
# one, and hands the proxy's client to the desktop.
vmconnect_test() {
    local work bin tests port pids=() reached
    work=$(mktemp -d)
    bin=$(dirname "$auth")
    tests=$(dirname "$test_plugin")
    openssl req -x509 -newkey rsa:2048 -nodes -days 1 -quiet -subj /CN=test \
        -keyout "$work/tls.key" -out "$work/tls.crt" 2> /dev/null
    "$tests/test-desktop" "$work/tls.crt" "$work/tls.key" alice 0123abcd \
        "$work/desktop.port" "$work/reached" > "$work/desktop.log" 2>&1 &
    pids+=($!)
    for _ in $(seq 50); do
        [[ -s $work/desktop.port ]] && break
        sleep 0.1
    done
    python3 "$here/fake-auth.py" "$work/auth.sock" "$(< "$work/desktop.port")" &
    pids+=($!)
    systemd-socket-activate --inetd --accept --listen="$work/greeter.sock" \
        "$bin/patrone-remote-desktop-greeter" --certificate "$work/tls.crt" --key "$work/tls.key" \
        --auth-socket "$work/auth.sock" --keyboard us 2> "$work/greeter.log" &
    pids+=($!)
    port=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
    sed -e "s|^Host=.*|Host=127.0.0.1|" -e "s|^Port=.*|Port=$port|" \
        -e "s|^Modules=.*|Modules=|" -e "s|^Required=.*|Required=|" \
        -e "s|^Greeter=.*|Greeter=$work/greeter.sock\nAllowLocal=true|" \
        -e "s|/var/lib/patrone-remote-desktop/vmconnect|$work|" \
        "$here/../data/vmconnect.ini" > "$work/vmconnect.ini"
    "$tests/test-proxy" "$work/vmconnect.ini" "$bin/proxy-patrone-vmconnect-plugin.so" \
        > "$work/proxy.log" 2>&1 &
    pids+=($!)
    for _ in $(seq 50); do
        [[ -n $(ss -Hltn "sport = :$port") ]] && break
        sleep 0.1
    done

    TEST_CLIENT_SOUND=1 WLOG_FILTER=com.freerdp.channels.rdpsnd.client:DEBUG \
        "$tests/test-client" 127.0.0.1 "$port" 12 $'alice\twrong\n' $'right\n' > "$work/client.log" 2>&1 || true
    reached=$(cat "$work/reached" 2> /dev/null || true)
    # VMConnect's own connection stays up throughout: activated by the proxy,
    # again for the login screen, and again for the desktop. And it's told
    # the account has signed in, as Windows tells it, which VMConnect waits
    # for before letting its window be resized.
    if grep -q "signed in alice; opening their desktop" "$work/greeter.log" && [[ $reached == alice ]] &&
        grep -q "^connected for 1[0-9] seconds, activated 3 times" "$work/client.log" &&
        grep -q "^the server says alice is signed in" "$work/client.log"; then
        echo "ok   vmconnect: the login screen, then the account's desktop, on one connection"
    else
        echo "FAIL vmconnect: the login screen, then the account's desktop (reached \"$reached\")"
        for log in greeter proxy desktop client; do
            echo "--- $log"
            tail -n 20 "$work/$log.log"
        done
        failures=$((failures + 1))
    fi

    # The desktop's sound reaches the client: GNOME Remote Desktop's first
    # sound message comes before its channel is open, and the proxy drops it
    # (the desktop gave up on sound ten seconds later), so the plugin has the
    # desktop send sound over the static channel. The client's log shows the
    # sound arriving, and the desktop hears back that it was played.
    if grep -q "^the client takes sound over rdpsnd" "$work/desktop.log" &&
        grep -q "^the client played sound block" "$work/desktop.log" &&
        grep -q -E '\[static\] Wave(2PDU|Info)' "$work/client.log"; then
        echo "ok   vmconnect: the desktop's sound reaches VMConnect"
    else
        echo "FAIL vmconnect: the desktop's sound reaches VMConnect"
        echo "--- desktop"
        tail -n 20 "$work/desktop.log"
        echo "--- client"
        grep -i -E 'rdpsnd|wave|sound' "$work/client.log" | tail -n 20
        echo "--- proxy"
        grep -i -E 'AUDIO_PLAYBACK|rdpsnd|sound' "$work/proxy.log" | tail -n 10
        failures=$((failures + 1))
    fi

    # As shipped, only the Hyper-V host gets in: the plugin must find where a
    # connection comes from (once, it never could, and refused everyone) and
    # refuse one that isn't on a Hyper-V socket.
    port=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
    sed -e "s|^Port=.*|Port=$port|" -e '/^AllowLocal=/d' "$work/vmconnect.ini" > "$work/strict.ini"
    "$tests/test-proxy" "$work/strict.ini" "$bin/proxy-patrone-vmconnect-plugin.so" \
        > "$work/strict.log" 2>&1 &
    pids+=($!)
    for _ in $(seq 50); do
        [[ -n $(ss -Hltn "sport = :$port") ]] && break
        sleep 0.1
    done
    "$tests/test-client" 127.0.0.1 "$port" 3 > /dev/null 2>&1 || true
    if grep -q "refused a connection that didn't come over a Hyper-V socket" "$work/strict.log"; then
        echo "ok   vmconnect: only the Hyper-V host gets in"
    else
        echo "FAIL vmconnect: only the Hyper-V host gets in"
        grep -i -E 'refused|vmconnect' "$work/strict.log" | tail -n 5
        failures=$((failures + 1))
    fi
    kill "${pids[@]}" 2> /dev/null || true
    wait "${pids[@]}" 2> /dev/null || true
    rm -rf "$work"
}
if command -v systemd-socket-activate > /dev/null && command -v openssl > /dev/null; then
    vmconnect_test
else
    echo "skip vmconnect: needs systemd-socket-activate and openssl"
fi

if ((failures)); then
    echo "$failures test run(s) failed"
    exit 1
fi
echo "All tests passed"
