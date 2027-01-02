#!/bin/bash
set -euo pipefail
T="$RUNNER_TEMP/trust"
mkdir -p "$T"
ssh-keygen -q -t ed25519 -N '' -f "$T/host_key"
: > "$T/authorized_keys"
cat > "$T/sshd_config" <<EOF
Port 22222
ListenAddress 127.0.0.1
HostKey $T/host_key
PidFile $T/sshd.pid
AuthorizedKeysFile $T/authorized_keys
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
StrictModes no
LogLevel VERBOSE
EOF
sudo /usr/sbin/sshd -f "$T/sshd_config" -E "$T/sshd.log"
cleanup() {
  if [ -f "$T/sshd.pid" ]; then sudo kill "$(cat "$T/sshd.pid")" || true; fi
  cat "$T/sshd.log" || true
  rm -f "$T/host_key" "$T/host_key.pub"
}
trap cleanup EXIT
export TEST_RUNNER_TRUST_SSH_PORT=22222
TEST_RUNNER_TRUST_SSH_FINGERPRINT=$(python3 - "$T/host_key.pub" <<'PY'
import base64,hashlib,sys
blob=base64.b64decode(open(sys.argv[1]).read().split()[1])
print("SHA256:"+base64.b64encode(hashlib.sha256(blob).digest()).decode())
PY
)
export TEST_RUNNER_TRUST_SSH_FINGERPRINT
SIM=$(xcrun simctl list devices available | awk '/iPhone/ && !/iPhone SE|iPhone Duo/ { if (match($0, /[0-9A-F-]{36}/)) { id=substr($0, RSTART, RLENGTH) } } END { print id }')
test -n "$SIM"
xcrun simctl list devices available | grep "$SIM"
xcrun simctl boot "$SIM" || true
xcrun simctl bootstatus "$SIM" -b
set +e
xcodebuild test -skipPackagePluginValidation \
 -project MoshTerminal.xcodeproj -scheme MoshTerminal -configuration Debug \
 -destination "platform=iOS Simulator,id=$SIM" \
 -derivedDataPath "$T/dd" -resultBundlePath "$T/trust.xcresult" \
 -only-testing:MoshTerminalUITests/DuoLayoutUITests/testNewHostShowsTrustPrompt \
 CODE_SIGNING_ALLOWED=NO 2>&1 | tee "$T/test.log"
status=${PIPESTATUS[0]}
echo "test exit $status"
xcrun simctl io "$SIM" screenshot "$T/final.png" || true
xcrun xcresulttool export attachments --path "$T/trust.xcresult" --output-path "$T/attachments" || true
exit "$status"
