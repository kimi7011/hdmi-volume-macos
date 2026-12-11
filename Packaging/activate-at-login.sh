#!/bin/bash
set -euo pipefail

contents=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
app=${contents%/Contents}
binary="$contents/MacOS/HDMIVolume"
driver='/Library/Audio/Plug-Ins/HAL/HDMIVolume.driver'
account=$(/usr/bin/id -un)
log_directory="$HOME/Library/Logs/HDMI Volume"
app_log="$log_directory/login-app.log"

/bin/mkdir -p "$log_directory"
exec > "$log_directory/login.log" 2>&1
printf '登入啟動 %s\n' "$(/bin/date '+%Y-%m-%d %H:%M:%S')"

check_processes() {
    local command
    app_running=0
    recovery_running=0
    while IFS= read -r command; do
        case "$command" in
            "$binary"|"$binary --resume"|"$binary --activate-at-login"|"$binary --activate-at-login "*|"$binary --test-output "*) app_running=1 ;;
            "$binary --recover "*) recovery_running=1 ;;
        esac
    done < <(/bin/ps -xww -U "$account" -o command=)
}

route_active() {
    [[ "$1" == *'media: HDMI 音量控制'* && "$1" == *'alerts: HDMI 音量控制'* ]]
}

output_selected() {
    /usr/bin/grep -q '^HDMI selected: .' <<< "$1"
}

exit_if_app_is_running() {
    if (( ! app_running )); then return 0; fi
    if (( recovery_running )) && route_active "$1"; then
        printf '%s\n' 'HDMI 音量控制已啟用。'
    else
        printf '%s\n' 'HDMI 音量控制已在執行。'
    fi
    exit 0
}

# A live HDMI audio device can appear after login. Wait until the app can
# choose an output, including when the user selects one of several devices.
delay=2
restored=0
while [[ -x "$binary" && -d "$driver" ]]; do
    if [[ "$(/usr/bin/stat -f %Su /dev/console)" == "$account" ]]; then
        state=$("$binary" --check 2>/dev/null) || state=''
        check_processes
        exit_if_app_is_running "$state"
        if [[ "$state" == *'media: HDMI 音量控制'* || "$state" == *'alerts: HDMI 音量控制'* ]]; then
            if (( ! restored && ! recovery_running )); then
                restored=1
                "$binary" --recover-login-route
                continue
            fi
        fi
        if (( ! recovery_running )) && output_selected "$state"; then break; fi
    fi
    /bin/sleep "$delay"
    if [[ "$delay" -lt 10 ]]; then delay=$((delay + 2)); fi
done

if [[ ! -x "$binary" || ! -d "$driver" ]]; then exit 0; fi
check_processes
exit_if_app_is_running "$state"
: > "$app_log"
/usr/bin/open -g -a "$app" --stderr "$app_log" --args --activate-at-login

remaining=30
app_seen=0
waiting_logged=''
while (( remaining > 0 )); do
    if [[ ! -x "$binary" || ! -d "$driver" ]]; then exit 0; fi
    state=$("$binary" --check 2>/dev/null) || state=''
    check_processes
    authorization_state=$(/usr/bin/grep -Ex 'HDMI (keyboard|system audio) authorization (pending|ready|canceled)' "$app_log" | /usr/bin/tail -n 1) || authorization_state=''
    if [[ "$authorization_state" == *' authorization canceled' ]]; then
        printf '%s\n' '已取消這次 HDMI 音量控制登入啟動。'
        exit 0
    fi
    if (( app_running && recovery_running )) && route_active "$state" &&
        /usr/bin/grep -Fxq 'HDMI route active' "$app_log"; then
        printf '%s\n' 'HDMI 音量控制已啟用。'
        exit 0
    fi
    if (( app_seen && ! app_running )) || /usr/bin/grep -q '^HDMI error: ' "$app_log"; then
        printf '%s\n' 'HDMI 音量控制在登入啟動完成前結束。'
        exit 1
    fi
    if (( app_running )); then app_seen=1; fi
    if (( app_running )) && output_selected "$state" && [[ "$authorization_state" == *' authorization pending' ]]; then
        if [[ "$waiting_logged" != "$authorization_state" ]]; then
            case "$authorization_state" in
                'HDMI keyboard authorization pending') printf '%s\n' '正在等待鍵盤音量鍵授權。' ;;
                'HDMI system audio authorization pending') printf '%s\n' '正在等待系統音訊擷取授權。' ;;
            esac
            waiting_logged="$authorization_state"
        fi
        remaining=30
    else
        remaining=$((remaining - 1))
    fi
    /bin/sleep 1
done
printf '%s\n' '登入啟動檢查未觀察到 HDMI 音量控制。'
exit 1
