#!/system/bin/sh
# 诊断：DJI GUI 三个服务为什么起不来（只读 + 一次尝试启动）
# 失败必须能被看见：未定义变量直接中断（本脚本只读探查，不用 set -e，服务不是 active 属正常）
set -u
echo "===== display 相关服务 ====="
for u in init_display display weston weston-disp0 compositor; do
    printf "%-16s active=%-10s enabled=%s\n" "$u" "$(systemctl is-active $u 2>/dev/null)" "$(systemctl is-enabled $u 2>/dev/null)"
done
echo "===== wayland socket ====="
ls -l /run/user/root/ 2>/dev/null | head -10
echo "===== 尝试启动 dji_camera3 并抓输出 ====="
systemctl start dji_camera3 2>/tmp/start_err.txt
echo "rc=$?"
cat /tmp/start_err.txt 2>/dev/null
sleep 2
printf "dji_camera3 active=%s\n" "$(systemctl is-active dji_camera3 2>/dev/null)"
systemctl show -p ExecMainStatus -p Result -p MainPID dji_camera3 2>/dev/null
echo "===== 该 unit 的 ExecStart ====="
cat /lib/systemd/system/dji_camera3.service 2>/dev/null | head -20
