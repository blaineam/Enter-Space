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
# Android asks Google whether a new Wi-Fi network reaches the internet. On a runner that check fails now and then, and Android
# then never rejoins the emulator's Wi-Fi by itself, which the suite needs after turning it off. So: no check, and join afresh.
$adb shell settings put global captive_portal_mode 0
$adb shell svc wifi disable; sleep 3; $adb shell svc wifi enable
for _ in $(seq 1 30); do $adb shell cmd wifi status | grep -q '^Wifi is connected' && break; sleep 2; done
$adb shell cmd wifi status | grep '^Wifi is connected'
$adb devices
echo "$ANDROID_HOME/platform-tools" >> "$GITHUB_PATH"
# The suite turns Wi-Fi off and on again, so keep a note of what the emulator's networks were doing.
nohup bash -c "while sleep 5; do echo \"\$(date +%T) \$($adb shell 'cmd wifi status | sed -n \"1p;/connected/p\"; dumpsys connectivity | grep \"Active default\"' 2>&1 | cut -c1-110 | sort -u | tr '\n' ';')\"; done" > "$RUNNER_TEMP/network.log" 2>&1 &
