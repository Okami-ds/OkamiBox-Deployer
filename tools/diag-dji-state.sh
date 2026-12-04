#!/system/bin/sh
# 只读诊断：DJI 三个服务与显示进程状态
# 失败必须能被看见：未定义变量直接中断（本脚本只读探查，不用 set -e，服务不是 active 属正常）
set -u
echo "===== is-active ====="
for u in okamibox okamid gui sub_gui dji_camera3 weston; do
    printf "%-14s %s\n" "$u" "$(systemctl is-active $u 2>/dev/null)"
done
echo "===== is-enabled ====="
for u in gui sub_gui dji_camera3; do
    printf "%-14s %s\n" "$u" "$(systemctl is-enabled $u 2>/dev/null)"
done
echo "===== main pid / status ====="
systemctl show -p MainPID -p ExecMainStatus -p Result gui 2>/dev/null
systemctl show -p MainPID -p ExecMainStatus -p Result sub_gui 2>/dev/null
systemctl show -p MainPID -p ExecMainStatus -p Result dji_camera3 2>/dev/null
echo "===== processes ====="
ps -A -o PID,NAME 2>/dev/null | grep -E 'weston|dji|okami' | head -20
echo "===== okbox status ====="
/blackbox/okbox status 2>/dev/null | head -8
