#!/usr/bin/env bash
# Boot the `esl_qa` emulator the android suite looks for, on the port it uses, headless, on a Linux runner with KVM.
set -euo pipefail
API=35; IMG="system-images;android-$API;google_apis;x86_64"
echo 'KERNEL=="kvm", GROUP="kvm", MODE="0666", OPTIONS+="static_node=kvm"' | sudo tee /etc/udev/rules.d/99-kvm4all.rules >/dev/null
sudo udevadm control --reload-rules; sudo udevadm trigger --name-match=kvm
sdkmanager --install emulator platform-tools "$IMG" >/dev/null
echo no | avdmanager create avd --force -n esl_qa -k "$IMG" -d pixel_6 >/dev/null
nohup "$ANDROID_HOME/emulator/emulator" -avd esl_qa -port 5580 -no-window -gpu swiftshader_indirect -no-snapshot -no-audio -no-boot-anim \
  -memory 3072 > "$RUNNER_TEMP/emulator.log" 2>&1 &
adb="$ANDROID_HOME/platform-tools/adb -s emulator-5580"
timeout 300 $adb wait-for-device
for _ in $(seq 1 150); do [ "$($adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ] && break; sleep 2; done
[ "$($adb shell getprop sys.boot_completed | tr -d '\r')" = 1 ] || { tail -40 "$RUNNER_TEMP/emulator.log"; exit 1; }
# The suite turns Wi-Fi off and on, and reaches a server on this machine (10.0.2.2) over Wi-Fi and over mobile data. On a runner
# either can come up without passing any traffic. So prove both here, joining again until they do, before any test starts.
# Android's own check of a new Wi-Fi asks Google; when that one request is lost it never rejoins the network, so it is off.
$adb shell settings put global captive_portal_mode 0
$adb shell settings put global mobile_data_always_on 1
python3 -I -c 'import socket
s=socket.create_server(("127.0.0.1", 5999))
while True: c,_=s.accept(); c.sendall(b"here\n"); c.close()' & probe=$!
default() { $adb shell dumpsys connectivity | tr -d '\r' | sed -n 's/^Active default network: //p'; }
reaches() { for _ in $(seq 1 15); do [ "$(default)" != none ] && [ "$($adb shell 'timeout 3 nc 10.0.2.2 5999 </dev/null' | tr -d '\r')" = here ] && return 0; sleep 2; done; return 1; }
good=
for try in 1 2 3 4 5; do
  $adb shell svc data enable; $adb shell svc wifi disable; sleep 3
  if ! reaches; then echo "try $try: no traffic over mobile data (default network: $(default))"; $adb shell svc data disable; sleep 3; continue; fi
  $adb shell svc data disable; $adb shell svc wifi enable
  for _ in $(seq 1 30); do $adb shell cmd wifi status | grep -q '^Wifi is connected' && break; sleep 2; done
  sleep 3
  if ! $adb shell cmd wifi status | grep '^Wifi is connected' || ! reaches; then echo "try $try: no traffic over Wi-Fi"; continue; fi
  $adb shell svc data enable; sleep 5; good=1; echo "try $try: mobile data and Wi-Fi both work"; break
done
kill $probe
[ -n "$good" ] || { echo "::error::the emulator's networks never worked"; exit 1; }
$adb devices
echo "$ANDROID_HOME/platform-tools" >> "$GITHUB_PATH"
# The suite turns Wi-Fi off and on again, so keep a note of what the emulator's networks were doing.
nohup bash -c "while sleep 5; do echo \"\$(date +%T) \$($adb shell 'cmd wifi status | sed -n \"1p;/connected/p\"; dumpsys connectivity | grep \"Active default\"' 2>&1 | cut -c1-110 | sort -u | tr '\n' ';')\"; done" > "$RUNNER_TEMP/network.log" 2>&1 &
