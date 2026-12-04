#!/bin/sh
# 用「副本 + dd + 原子 mv」的方式改 GUI，绕开 ETXTBSY（运行中的可执行文件不能直接写）
set -e

ORIG=/usr/bin/dji_gui_on_disp0
NEW=/usr/bin/.dji_gui_new
BAK=/blackbox/okamibox/backup/dji_gui_on_disp0.orig
TMP=$(cd "$(dirname "$0")" && pwd)   # 补丁文件就在脚本同目录（工具会一起 push 到这里）

echo "=== 0. 前置 ==="
[ -f "$ORIG" ] || { echo "缺少 $ORIG"; exit 1; }
[ -f "$TMP/patch_str.bin" ] && [ -f "$TMP/patch_code.bin" ] || { echo "缺少补丁文件"; exit 1; }
echo "原有 md5: $(md5sum $ORIG | awk '{print $1}')"

echo "=== 1. 备份（如果还没备过）==="
mkdir -p "$(dirname $BAK)"
if [ -f "$BAK" ]; then
    echo "已有备份"
else
    mount -o remount,rw / 2>/dev/null || echo "（remount rw 提示：可能已经是 rw）"
    cp -p "$ORIG" "$BAK" && sync && echo "备份 -> $BAK"
fi

echo "=== 2. 复制一份副本 ==="
mount -o remount,rw / || { echo "remount rw 失败"; exit 1; }
rm -f "$NEW"
cp "$ORIG" "$NEW"
echo "副本 $(ls -l $NEW | awk '{print $5}') 字节，根分区剩余 $(df -k / | tail -1 | awk '{print $4}') KB"

echo "=== 3. 往副本里写补丁 ==="
dd if="$TMP/patch_str.bin"  of="$NEW" bs=1 seek=$((0xac8c2e)) conv=notrunc 2>&1 | tail -1
dd if="$TMP/patch_code.bin" of="$NEW" bs=1 seek=$((0x612220)) conv=notrunc 2>&1 | tail -1
# 2026-12-03 追加：同一个 stub 打到「系统信息」(onPressSystemInfo @0x6121e0)。
# 原因：法规/认证那一项的显示文字是压缩资源，用户找不到；系统信息是列表里常见的项。
if [ -f "$TMP/patch_code_sysinfo.bin" ]; then
    dd if="$TMP/patch_code_sysinfo.bin" of="$NEW" bs=1 seek=$((0x6121e0)) conv=notrunc 2>&1 | tail -1
fi
sync

echo "=== 4. 校验副本内容 ==="
echo -n "  字符串处: "; dd if="$NEW" bs=1 skip=$((0xac8c2e)) count=25 2>/dev/null; echo
echo -n "  代码处  : "; dd if="$NEW" bs=1 skip=$((0x612220)) count=12 2>/dev/null | od -An -tx1 | tr -d '\n'; echo
chmod 755 "$NEW"
# 权限回读：adb push / cp 都可能丢可执行位，这里必须确认（失败就停，别把坏文件换上去）
if ! test -x "$NEW"; then
    echo "chmod 后不可执行：$NEW"; exit 1
fi
echo "  权限回读：$(ls -l "$NEW" | awk '{print $1}')"

echo "=== 5. 原子替换（rename，不受 ETXTBSY 影响）==="
mv -f "$NEW" "$ORIG"
sync
mount -o remount,ro / 2>/dev/null || echo "（remount ro 提示：稍后手工确认）"
echo "  新 md5: $(md5sum $ORIG | awk '{print $1}')"

echo "=== 6. 重启 gui ==="
systemctl restart gui
sleep 3
if systemctl is-active --quiet gui; then
    echo "  gui: active ✓"
else
    echo "  ⚠ gui 未启动，回滚命令："
    echo "    mount -o remount,rw / && cp $BAK $ORIG && sync && mount -o remount,ro / && systemctl restart gui"
fi

echo
echo "完成。现在「设置 → 法规信息」会执行: systemctl start okamibox"
