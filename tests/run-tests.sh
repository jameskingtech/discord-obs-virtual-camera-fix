#!/usr/bin/env bash
# Tests for v4l2loopback-pipewire-nodes.
# They run the real script against a fake sysfs tree and a small stateful fake
# of PipeWire (pw-dump, pw-cli) plus fake udevadm, systemctl and sleep, so they
# need neither PipeWire nor a v4l2loopback device.

set -euo pipefail

script="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/v4l2loopback-pipewire-nodes"
real_sleep=$(command -v sleep)
output_only_caps=0x05200002
capture_caps=0x05200001
failed_tests=()
current_test_failed=0

fail() {
    echo "    FAIL: $*"
    current_test_failed=1
}

assert_equals() {
    local expected=$1 actual=$2 what=$3
    [[ "$expected" == "$actual" ]] || fail "$what: expected '$expected', got '$actual'"
}

assert_contains() {
    local haystack=$1 needle=$2 what=$3
    [[ "$haystack" == *"$needle"* ]] || fail "$what: '$needle' not found in: $haystack"
}

# ---------------------------------------------------------------- sandbox ---

make_sandbox() {
    sandbox=$(mktemp -d)
    mkdir -p "$sandbox"/{sysfs,bin,home}
    echo '[]' >"$sandbox/pipewire.json"
    : >"$sandbox/calls.log"

    cat >"$sandbox/bin/pw-dump" <<'EOF'
#!/usr/bin/env bash
echo "pw-dump" >>"$FAKE_DIR/calls.log"
[[ -e "$FAKE_DIR/pipewire-is-down" ]] && { echo "pw-dump: can't connect" >&2; exit 1; }
cat "$FAKE_DIR/pipewire.json"
EOF

    cat >"$sandbox/bin/pw-cli" <<'EOF'
#!/usr/bin/env bash
state="$FAKE_DIR/pipewire.json"
prop() { sed -n "s/.*$1 = \"\([^\"]*\)\".*/\1/p" <<<"$2"; }
# The real pw-cli reports a failed request on its output and still exits 0.
if [[ -e "$FAKE_DIR/pw-cli-requests-fail" ]]; then
    echo "pw-cli $1 (failed)" >>"$FAKE_DIR/calls.log"
    echo "Error: \"$1: request failed\""
    exit 0
fi
case "$1" in
    create-node)
        echo "pw-cli create-node $2" >>"$FAKE_DIR/calls.log"
        managed=null
        grep -q 'v4l2loopback-pipewire-nodes.managed = true' <<<"$3" && managed=true
        jq --arg path "$(prop 'api\.v4l2\.path' "$3")" --arg name "$(prop 'node\.name' "$3")" \
            --arg description "$(prop 'node\.description' "$3")" --arg raw "$3" --argjson managed "$managed" '
            . + [{
                id: ((map(.id) | max // 100) + 1),
                type: "PipeWire:Interface:Node",
                raw: $raw,
                info: { props: {
                    "api.v4l2.path": $path,
                    "node.name": $name,
                    "node.description": $description,
                    "v4l2loopback-pipewire-nodes.managed": $managed
                } }
            }]' "$state" >"$state.new"
        mv "$state.new" "$state"
        ;;
    destroy)
        echo "pw-cli destroy $2" >>"$FAKE_DIR/calls.log"
        jq --argjson id "$2" 'map(select(.id != $id))' "$state" >"$state.new"
        mv "$state.new" "$state"
        ;;
esac
EOF

    cat >"$sandbox/bin/udevadm" <<'EOF'
#!/usr/bin/env bash
# Bounded so that a script which never gets there fails the test instead of
# hanging it.
wait_until() {
    local attempt
    for (( attempt = 0; attempt < 100; attempt++ )); do
        eval "$1" && return
        "$REAL_SLEEP" 0.05
    done
}
wait_for_startup_pass() { wait_until '(( $(grep -c pw-dump "$FAKE_DIR/calls.log") >= 2 ))'; }
managed_node_count() { jq length "$FAKE_DIR/pipewire.json"; }
echo "monitor will print the received events for:"
[[ -f "$FAKE_DIR/udev-events.sh" ]] && source "$FAKE_DIR/udev-events.sh"
exit 0
EOF

    cat >"$sandbox/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
echo "systemctl $*" >>"$FAKE_DIR/calls.log"
case "$*" in
    *is-active*) echo active ;;
    *is-enabled*) echo enabled ;;
esac
EOF

    cat >"$sandbox/bin/sleep" <<'EOF'
#!/usr/bin/env bash
echo "sleep $*" >>"$FAKE_DIR/calls.log"
[[ -f "$FAKE_DIR/on-sleep.sh" ]] && source "$FAKE_DIR/on-sleep.sh"
exit 0
EOF
    chmod +x "$sandbox"/bin/*
}

run_script() {
    env FAKE_DIR="$sandbox" REAL_SLEEP="$real_sleep" HOME="$sandbox/home" XDG_CONFIG_HOME= \
        V4L2LOOPBACK_SYSFS_DIR="$sandbox/sysfs" PATH="$sandbox/bin:$PATH" \
        bash "${SCRIPT_UNDER_TEST:-$script}" "$@"
}

add_loopback_device() {
    local name=$1 label=$2
    mkdir -p "$sandbox/sysfs/$name"
    printf '%s\n' "$label" >"$sandbox/sysfs/$name/name"
    echo 10 >"$sandbox/sysfs/$name/max_openers"
}

add_non_loopback_virtual_device() {
    mkdir -p "$sandbox/sysfs/$1"
    echo "Some Other Virtual Device" >"$sandbox/sysfs/$1/name"
}

remove_device() { rm -r "${sandbox:?}/sysfs/$1"; }

append_pipewire_object() {
    jq --argjson object "$1" '. + [$object]' "$sandbox/pipewire.json" >"$sandbox/pipewire.json.new"
    mv "$sandbox/pipewire.json.new" "$sandbox/pipewire.json"
}

wireplumber_probed() {
    local path=$1 caps=$2
    jq --arg path "$path" 'map(select(.type != "PipeWire:Interface:Device" or .info.props["api.v4l2.path"] != $path))' \
        "$sandbox/pipewire.json" >"$sandbox/pipewire.json.new"
    mv "$sandbox/pipewire.json.new" "$sandbox/pipewire.json"
    append_pipewire_object "$(jq -n --arg path "$path" --arg caps "$caps" '{
        id: (now * 1000000 | floor), type: "PipeWire:Interface:Device",
        info: { props: { "api.v4l2.path": $path, "api.v4l2.cap.device-caps": $caps } } }')"
}

add_wireplumber_camera_node() {
    append_pipewire_object "$(jq -n --arg path "$1" '{
        id: 50, type: "PipeWire:Interface:Node",
        info: { props: { "api.v4l2.path": $path, "node.name": "v4l2_input.made_by_wireplumber" } } }')"
}

managed_nodes_in_fake() {
    jq -r '.[] | select(.type == "PipeWire:Interface:Node" and .info.props["v4l2loopback-pipewire-nodes.managed"] != null)
        | "\(.info.props["api.v4l2.path"]) \(.info.props["node.name"])"' "$sandbox/pipewire.json" | sort
}

calls() { grep -c -- "$1" "$sandbox/calls.log" || true; }

# ------------------------------------------------------------------ tests ---

test_creates_camera_node_for_loopback_that_wireplumber_saw_as_output_only() {
    add_loopback_device video0 "OBS Virtual Camera"
    wireplumber_probed /dev/video0 "$output_only_caps"

    run_script sync >/dev/null

    assert_equals "/dev/video0 v4l2_input.obs_virtual_camera" "$(managed_nodes_in_fake)" "managed nodes"
    local raw
    raw=$(jq -r '.[] | select(.raw) | .raw' "$sandbox/pipewire.json")
    assert_contains "$raw" 'factory.name = api.v4l2.source' "node properties"
    assert_contains "$raw" 'node.description = "OBS Virtual Camera"' "node properties"
    assert_contains "$raw" 'media.class = "Video/Source"' "node properties"
    assert_contains "$raw" 'media.role = "Camera"' "node properties"
    assert_contains "$raw" 'object.linger = true' "node properties"
}

test_repeated_sync_keeps_exactly_one_node() {
    add_loopback_device video0 "OBS Virtual Camera"
    wireplumber_probed /dev/video0 "$output_only_caps"

    run_script sync >/dev/null
    run_script sync >/dev/null

    assert_equals "/dev/video0 v4l2_input.obs_virtual_camera" "$(managed_nodes_in_fake)" "managed nodes"
    assert_equals 1 "$(calls 'pw-cli create-node')" "create-node calls"
    assert_equals 0 "$(calls 'pw-cli destroy')" "destroy calls"
}

test_leaves_device_alone_when_wireplumber_saw_it_as_camera() {
    add_loopback_device video0 "OBS Virtual Camera"
    wireplumber_probed /dev/video0 "$capture_caps"

    run_script sync >/dev/null

    assert_equals "" "$(managed_nodes_in_fake)" "managed nodes"
}

test_removes_own_node_once_wireplumber_provides_the_camera() {
    add_loopback_device video0 "OBS Virtual Camera"
    wireplumber_probed /dev/video0 "$output_only_caps"
    run_script sync >/dev/null

    wireplumber_probed /dev/video0 "$capture_caps"
    run_script sync >/dev/null

    assert_equals "" "$(managed_nodes_in_fake)" "managed nodes"
}

test_creates_node_when_wireplumber_never_probed_the_device() {
    add_loopback_device video0 "OBS Virtual Camera"

    run_script sync >/dev/null

    assert_equals "/dev/video0 v4l2_input.obs_virtual_camera" "$(managed_nodes_in_fake)" "managed nodes"
}

test_removes_node_when_device_disappears() {
    add_loopback_device video0 "OBS Virtual Camera"
    run_script sync >/dev/null

    remove_device video0
    run_script sync >/dev/null

    assert_equals "" "$(managed_nodes_in_fake)" "managed nodes"
}

test_follows_device_to_a_new_number() {
    add_loopback_device video0 "OBS Virtual Camera"
    run_script sync >/dev/null

    remove_device video0
    add_loopback_device video3 "OBS Virtual Camera"
    run_script sync >/dev/null

    assert_equals "/dev/video3 v4l2_input.obs_virtual_camera" "$(managed_nodes_in_fake)" "managed nodes"
}

test_ignores_virtual_devices_that_are_not_v4l2loopback() {
    add_non_loopback_virtual_device video5

    run_script sync >/dev/null

    assert_equals "" "$(managed_nodes_in_fake)" "managed nodes"
    assert_equals 0 "$(calls 'pw-cli')" "pw-cli calls"
}

test_never_removes_nodes_it_did_not_create() {
    add_wireplumber_camera_node /dev/video0

    run_script sync >/dev/null

    assert_equals 0 "$(calls 'pw-cli destroy')" "destroy calls"
    assert_equals 1 "$(jq '[.[] | select(.id == 50)] | length' "$sandbox/pipewire.json")" "WirePlumber node still present"
}

test_gives_devices_with_the_same_label_distinct_node_names() {
    add_loopback_device video0 "Virtual Camera"
    add_loopback_device video1 "Virtual Camera"

    run_script sync >/dev/null
    run_script sync >/dev/null

    assert_equals $'/dev/video0 v4l2_input.virtual_camera\n/dev/video1 v4l2_input.virtual_camera_video1' \
        "$(managed_nodes_in_fake)" "managed nodes"
    assert_equals 2 "$(calls 'pw-cli create-node')" "create-node calls"
}

test_strips_characters_that_would_break_the_node_properties() {
    add_loopback_device video0 'My "Studio" \ Cam #2!'

    run_script sync >/dev/null

    assert_equals "/dev/video0 v4l2_input.my_studio_cam_2" "$(managed_nodes_in_fake)" "managed nodes"
    assert_equals 'My Studio  Cam 2!' \
        "$(jq -r '.[] | select(.raw) | .info.props["node.description"]' "$sandbox/pipewire.json")" "description"
}

test_node_name_drops_leading_and_trailing_punctuation() {
    add_loopback_device video0 "!!Cam!!"

    run_script sync >/dev/null

    assert_equals "/dev/video0 v4l2_input.cam" "$(managed_nodes_in_fake)" "managed nodes"
}

test_label_without_ascii_letters_gets_a_fallback_node_name() {
    add_loopback_device video0 "カメラ"

    run_script sync >/dev/null

    assert_equals "/dev/video0 v4l2_input.v4l2loopback" "$(managed_nodes_in_fake)" "managed nodes"
    assert_equals "カメラ" \
        "$(jq -r '.[] | select(.raw) | .info.props["node.description"]' "$sandbox/pipewire.json")" "description"
}

test_fails_loudly_when_pipewire_rejects_the_node() {
    add_loopback_device video0 "OBS Virtual Camera"
    touch "$sandbox/pw-cli-requests-fail"

    local output status=0
    output=$(run_script sync 2>&1) || status=$?

    assert_equals 1 "$status" "exit status"
    assert_contains "$output" "pw-cli create-node failed" "error message"
    [[ "$output" != *"created camera node"* ]] || fail "claimed to have created a node: $output"
}

test_fails_instead_of_duplicating_when_pipewire_state_is_unreadable() {
    add_loopback_device video0 "OBS Virtual Camera"
    run_script sync >/dev/null
    echo "warning: not json" >"$sandbox/pipewire.json"

    local status=0
    run_script sync >/dev/null 2>&1 || status=$?

    assert_equals 1 "$status" "exit status"
    assert_equals 1 "$(calls 'pw-cli create-node')" "create-node calls"
}

test_status_says_when_pipewire_is_unreachable() {
    touch "$sandbox/pipewire-is-down"

    local output status=0
    output=$(run_script status 2>&1) || status=$?

    assert_equals 1 "$status" "exit status"
    assert_contains "$output" "cannot talk to PipeWire" "error message"
}

test_watch_removes_node_when_device_is_unplugged() {
    add_loopback_device video0 "OBS Virtual Camera"
    cat >"$sandbox/udev-events.sh" <<EOF
wait_until '[[ \$(managed_node_count) == 1 ]]'
[[ \$(managed_node_count) == 1 ]] || echo "node missing before unplug" >>"\$FAKE_DIR/calls.log"
rm -r "\$FAKE_DIR/sysfs/video0"
echo "UDEV  [1234.5678] remove   /devices/virtual/video4linux/video0 (video4linux)"
EOF

    run_script watch >/dev/null 2>&1 || true

    assert_equals "" "$(managed_nodes_in_fake)" "managed nodes"
    assert_equals 0 "$(calls 'node missing before unplug')" "startup pass created the node"
}

test_watch_creates_node_when_device_is_hotplugged() {
    cat >"$sandbox/udev-events.sh" <<EOF
wait_for_startup_pass
[[ \$(managed_node_count) == 0 ]] || echo "node existed before hotplug" >>"\$FAKE_DIR/calls.log"
mkdir -p "\$FAKE_DIR/sysfs/video0"
echo "OBS Virtual Camera" >"\$FAKE_DIR/sysfs/video0/name"
echo 10 >"\$FAKE_DIR/sysfs/video0/max_openers"
echo "UDEV  [1234.5678] add      /devices/virtual/video4linux/video0 (video4linux)"
EOF

    local status=0
    run_script watch >/dev/null 2>&1 || status=$?

    assert_equals "/dev/video0 v4l2_input.obs_virtual_camera" "$(managed_nodes_in_fake)" "managed nodes"
    assert_equals 0 "$(calls 'node existed before hotplug')" "nodes before the hotplug event"
    assert_equals 1 "$status" "exit status once udevadm monitor ends"
}

test_watch_ignores_events_that_are_not_add_or_remove() {
    cat >"$sandbox/udev-events.sh" <<EOF
wait_for_startup_pass
echo "UDEV  [1234.5678] change   /devices/virtual/video4linux/video0 (video4linux)"
EOF

    run_script watch >/dev/null 2>&1 || true

    assert_equals 2 "$(calls 'pw-dump')" "pw-dump calls (startup pass only)"
}

test_watch_waits_for_wireplumber_to_probe_before_deciding() {
    add_loopback_device video0 "OBS Virtual Camera"
    cat >"$sandbox/on-sleep.sh" <<EOF
jq '. + [{ id: 7, type: "PipeWire:Interface:Device",
    info: { props: { "api.v4l2.path": "/dev/video0", "api.v4l2.cap.device-caps": "$capture_caps" } } }]' \
    "\$FAKE_DIR/pipewire.json" >"\$FAKE_DIR/pipewire.json.new"
mv "\$FAKE_DIR/pipewire.json.new" "\$FAKE_DIR/pipewire.json"
EOF

    run_script watch >/dev/null 2>&1 || true

    assert_equals "" "$(managed_nodes_in_fake)" "managed nodes"
    assert_equals 1 "$(calls '^sleep')" "waits before WirePlumber's probe showed up"
}

test_install_puts_script_and_unit_in_place_and_starts_service() {
    run_script install >/dev/null

    local installed="$sandbox/home/.local/bin/v4l2loopback-pipewire-nodes"
    local unit="$sandbox/home/.config/systemd/user/v4l2loopback-pipewire-nodes.service"
    [[ -x "$installed" ]] || fail "installed script missing or not executable"
    cmp -s "${SCRIPT_UNDER_TEST:-$script}" "$installed" || fail "installed script differs from the source"
    assert_contains "$(cat "$unit")" 'ExecStart=%h/.local/bin/v4l2loopback-pipewire-nodes watch' "unit file"
    assert_contains "$(cat "$unit")" 'WantedBy=pipewire.service' "unit file"
    assert_equals 1 "$(calls 'systemctl --user daemon-reload')" "daemon-reload calls"
    assert_equals 1 "$(calls 'systemctl --user enable v4l2loopback-pipewire-nodes.service')" "enable calls"
    assert_equals 1 "$(calls 'systemctl --user restart v4l2loopback-pipewire-nodes.service')" "restart calls"
}

test_install_can_be_rerun_from_the_installed_copy() {
    run_script install >/dev/null

    SCRIPT_UNDER_TEST="$sandbox/home/.local/bin/v4l2loopback-pipewire-nodes" run_script install >/dev/null \
        || fail "reinstalling from the installed copy failed"
}

test_install_reports_missing_dependencies() {
    local bare_path="$sandbox/bare" output status=0
    mkdir -p "$bare_path"
    ln -s "$(command -v bash)" "$bare_path/bash"
    ln -s "$sandbox/bin/systemctl" "$sandbox/bin/udevadm" "$sandbox/bin/pw-cli" "$bare_path/"

    output=$(env FAKE_DIR="$sandbox" HOME="$sandbox/home" PATH="$bare_path" "$bare_path/bash" "$script" install 2>&1) || status=$?

    assert_equals 1 "$status" "exit status"
    assert_contains "$output" "missing required commands: pw-dump jq" "error message"
    [[ ! -e "$sandbox/home/.local/bin/v4l2loopback-pipewire-nodes" ]] || fail "installed despite missing dependencies"
}

test_uninstall_removes_files_service_and_own_nodes() {
    add_loopback_device video0 "OBS Virtual Camera"
    add_wireplumber_camera_node /dev/video9
    run_script install >/dev/null
    run_script sync >/dev/null

    run_script uninstall >/dev/null

    [[ ! -e "$sandbox/home/.local/bin/v4l2loopback-pipewire-nodes" ]] || fail "script still installed"
    [[ ! -e "$sandbox/home/.config/systemd/user/v4l2loopback-pipewire-nodes.service" ]] || fail "unit file still present"
    assert_equals "" "$(managed_nodes_in_fake)" "managed nodes"
    assert_equals 1 "$(jq '[.[] | select(.id == 50)] | length' "$sandbox/pipewire.json")" "WirePlumber node still present"
    assert_equals 1 "$(calls 'systemctl --user disable --now v4l2loopback-pipewire-nodes.service')" "disable calls"
}

test_uninstall_still_removes_files_when_pipewire_is_unreachable() {
    run_script install >/dev/null
    touch "$sandbox/pipewire-is-down"

    local output
    output=$(run_script uninstall)

    [[ ! -e "$sandbox/home/.local/bin/v4l2loopback-pipewire-nodes" ]] || fail "script still installed"
    [[ ! -e "$sandbox/home/.config/systemd/user/v4l2loopback-pipewire-nodes.service" ]] || fail "unit file still present"
    assert_contains "$output" "Could not reach PipeWire" "uninstall output"
}

test_status_explains_each_device() {
    add_loopback_device video0 "OBS Virtual Camera"
    add_loopback_device video1 "Seen As Camera"
    wireplumber_probed /dev/video0 "$output_only_caps"
    wireplumber_probed /dev/video1 "$capture_caps"
    run_script sync >/dev/null
    add_loopback_device video2 "Not Synced Yet"

    local output
    output=$(run_script status)

    assert_contains "$output" "/dev/video0 (OBS Virtual Camera): camera node provided by this script" "status"
    assert_contains "$output" "/dev/video1 (Seen As Camera): WirePlumber provides the camera node" "status"
    assert_contains "$output" "/dev/video2 (Not Synced Yet): NO camera node" "status"
}

test_status_says_so_when_no_loopback_device_exists() {
    assert_contains "$(run_script status)" "No v4l2loopback device present." "status"
}

test_unknown_command_prints_usage() {
    local output status=0
    output=$(run_script frobnicate 2>&1) || status=$?

    assert_equals 2 "$status" "exit status"
    assert_contains "$output" "Usage: v4l2loopback-pipewire-nodes install" "usage"
}

# ----------------------------------------------------------------- runner ---

for test_name in $(declare -F | awk '$3 ~ /^test_/ { print $3 }'); do
    current_test_failed=0
    make_sandbox
    echo "$test_name"
    "$test_name"
    rm -rf "$sandbox"
    (( current_test_failed )) && failed_tests+=("$test_name")
done

echo
if (( ${#failed_tests[@]} > 0 )); then
    echo "${#failed_tests[@]} test(s) failed:"
    printf '  %s\n' "${failed_tests[@]}"
    exit 1
fi
echo "All tests passed."
