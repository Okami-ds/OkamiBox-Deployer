#!/system/bin/sh
# 验证"退出 okbox 后 DJI 能否回来"（ExecStopPost 兜底），然后按结果恢复现场
# 失败必须能被看见：未定义变量直接中断（本脚本只读探查，不用 set -e，服务不是 active 属正常）
set -u
echo "===== 停 okamibox（触发 ExecStopPost 恢复 DJI） ====="
systemctl stop okamibox
i=0
while [ $i -lt 20 ]; do
    sleep 1
    if systemctl is-active gui >/dev/null 2>&1; then
        break
    fi
    i=$((i+1))
done
echo "等待 ${i}s 后："
for u in okamibox gui sub_gui dji_camera3 init_display; do
    printf "  %-14s %s\n" "$u" "$(systemctl is-active $u 2>/dev/null)"
done
GUI_OK=0
if systemctl is-active gui >/dev/null 2>&1; then
    GUI_OK=1
fi
if [ "$GUI_OK" = "1" ]; then
    echo "RESTORE_OK DJI 界面已恢复（停 okbox 不再黑屏）"
else
    echo "RESTORE_FAIL DJI 起不来；先把 okbox 拉回来保证屏幕可用"
    systemctl start dji_camera3
    sleep 1
    systemctl start sub_gui
    sleep 1
    systemctl start gui
    sleep 1
    for u in gui sub_gui dji_camera3; do
        printf "  重试 %-14s %s\n" "$u" "$(systemctl is-active $u 2>/dev/null)"
    done
fi
echo "===== 现状 ====="
/blackbox/okbox status 2>/dev/null | head -8
