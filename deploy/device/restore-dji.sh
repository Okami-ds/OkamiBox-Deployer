#!/system/bin/sh
# 把 DJI 界面救回来（okbox 进程被 SIGKILL / 单元留在 masked 时用）
#
# 用法（设备上）：
#   sh /blackbox/okamibox/current/deploy/restore-dji.sh
# 或（主机上）：
#   adb shell sh /data/local/tmp/restore-dji.sh
#
# 背景：okbox 的 deep 档会 `systemctl stop + mask --runtime` 掉
#   gui / sub_gui / dji_camera3。如果进程来不及清理就被杀，这三个单元会留在
#   masked/stopped —— 相机界面就"卡住/黑屏"了。此脚本无条件恢复。
set -u

echo "== 恢复前:"
systemctl is-active gui sub_gui dji_camera3 2>/dev/null | tr '\n' ' '
echo

systemctl unmask gui sub_gui dji_camera3 2>/dev/null
systemctl daemon-reload 2>/dev/null

systemctl start dji_camera3 2>/dev/null
sleep 1
systemctl start sub_gui 2>/dev/null
sleep 1
systemctl start gui 2>/dev/null
sleep 5

echo "== 恢复后:"
systemctl is-active gui sub_gui dji_camera3 2>/dev/null | tr '\n' ' '
echo
echo "gui 进程数: $(pgrep -f dji_gui | wc -l)"
echo "背光: p0=$(cat /sys/class/backlight/panel0-backlight/brightness 2>/dev/null) p1=$(cat /sys/class/backlight/panel1-backlight/brightness 2>/dev/null)"
echo "DONE"
