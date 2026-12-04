#!/system/bin/sh
# OkamiBox 手工部署 v2（2026-12-04）
#
# 为什么需要 v2：真机实测「systemctl stop okamibox」会触发 ExecStopPost 里的
#   DJI 恢复链（unmask + start dji_camera3/sub_gui/gui），而 DJI 那套会重新初始化
#   USB gadget（dji_ftpd / dji_blackbox）→ **adb 连接当场消失**，部署脚本被挂死
#   在半路（两次都复现在同一行）。
#   所以：部署期间用 run 级 drop-in 把 ExecStopPost 临时清空，装完再恢复。
set -e

SRC=/blackbox/tmp/okamibox.new
DST=/blackbox/okamibox/current/bin/okamibox
DROPIN_DIR=/run/systemd/system/okamibox.service.d
DROPIN=$DROPIN_DIR/norestore.conf

if [ ! -f "$SRC" ]; then
    echo "DEPLOY_FAIL 源文件不存在: $SRC"
    exit 2
fi
SZ=$(wc -c < "$SRC")
HDR=$(head -c 4 "$SRC" | od -An -c | tr -d ' \n')
echo "源: $SRC 大小=$SZ 头=$HDR"
case "$HDR" in
*177*E*L*F*) ;;
*)
    echo "DEPLOY_FAIL 不是 ELF（头=$HDR）"
    exit 3
    ;;
esac

mkdir -p "$DROPIN_DIR"
printf '[Service]\nExecStopPost=\n' > "$DROPIN"
systemctl daemon-reload
echo "已临时清空 ExecStopPost（避免停服务时 DJI 抢回 USB）"

systemctl stop okamibox
sleep 1
cat "$SRC" > "$DST"
chmod 755 "$DST"
sync
NEWSZ=$(wc -c < "$DST")
if [ "$NEWSZ" != "$SZ" ]; then
    echo "DEPLOY_FAIL 大小不一致 期望=$SZ 实际=$NEWSZ"
    rm -f "$DROPIN"
    systemctl daemon-reload
    systemctl start okamibox
    exit 4
fi

systemctl start okamibox
rm -f "$DROPIN"
systemctl daemon-reload
sleep 2
echo "DEPLOY_OK 大小=$NEWSZ okamibox=$(systemctl is-active okamibox)"
echo "ExecStopPost 已恢复：$(systemctl show -p ExecStopPost okamibox | cut -c1-60)"
