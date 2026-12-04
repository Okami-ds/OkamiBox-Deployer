#!/bin/sh
# ============================================================================
# deploy/device/deploy-rollback.sh —— 设备侧回滚（回到指定版本目录，含回滚后自检）
#
#   sh deploy-rollback.sh [--root <dir>] [--seq <n>] [--no-selfcheck] [--sim] [--force]
#
# 默认行为：回到 backup/ 中「小于当前 seq 的最大备份」。--seq 0 同默认。
# 失败语义：切换后若自检失败，自动把 current 切回原版本并写回原 seq，然后非零退出。
# ============================================================================

set -u

OK_SELF_DIR="${0%/*}"
if [ "$OK_SELF_DIR" = "$0" ]; then OK_SELF_DIR="."; fi
if [ ! -f "$OK_SELF_DIR/lib.sh" ]; then
    printf 'OK-ERR step=bootstrap file=lib.sh code=3\n'
    printf 'OK-EXPECT lib.sh 与 deploy-rollback.sh 同目录\n'
    printf 'OK-ACTUAL 找不到 %s/lib.sh\n' "$OK_SELF_DIR"
    exit 3
fi
. "$OK_SELF_DIR/lib.sh"

ROOT_ARG=""
MANIFEST_SH=""
TARGET_SEQ=0
NO_SELFCHECK=0
FORCE=0

usage() {
    cat <<'USAGE'
用法: sh deploy-rollback.sh [选项]

  --root <dir>        安装根（默认从落点表读，落点表默认 <root>/deploy/install-manifest.sh）
  --manifest-sh <f>   显式指定落点表
  --seq <n>           回到指定版本（默认：小于当前 seq 的最大备份）
  --no-selfcheck      跳过回滚后自检（不推荐）
  --force             跳过备份完整性校验（不推荐）
  --sim               仿真模式（PC 演练用）
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        --root) ROOT_ARG="$2"; shift 2 ;;
        --root=*) ROOT_ARG="${1#--root=}"; shift ;;
        --manifest-sh) MANIFEST_SH="$2"; shift 2 ;;
        --manifest-sh=*) MANIFEST_SH="${1#--manifest-sh=}"; shift ;;
        --seq) TARGET_SEQ="$2"; shift 2 ;;
        --seq=*) TARGET_SEQ="${1#--seq=}"; shift ;;
        --no-selfcheck) NO_SELFCHECK=1; shift ;;
        --force) FORCE=1; shift ;;
        --sim) OK_SIM=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *)
            printf 'OK-ERR step=usage file=%s code=2\n' "$1"
            printf 'OK-EXPECT 合法参数\n'
            printf 'OK-ACTUAL 未知参数 %s\n' "$1"
            usage
            exit 2
            ;;
    esac
done

if [ "$OK_SIM" = "1" ]; then
    printf '[%s][WARN][sim] SIM 模式：权限位与符号链接用文件记录模拟。\n' "$(ok_ts)"
fi

# --- 1. 准备 -----------------------------------------------------------------
ok_step prepare "加载落点表"
if [ -z "$MANIFEST_SH" ]; then
    _root_try="${ROOT_ARG:-${OKAMIBOX_ROOT:-/blackbox/okamibox}}"
    # 落点表在版本目录里（current/deploy/），真机上 root/deploy 并不存在
    for _c in "$_root_try/current/deploy/install-manifest.sh" \
              "$_root_try/deploy/install-manifest.sh" \
              "$_root_try/upgrade/staging/payload/deploy/install-manifest.sh"; do
        if [ -f "$_c" ]; then MANIFEST_SH="$_c"; break; fi
    done
    if [ -z "$MANIFEST_SH" ]; then
        MANIFEST_SH="$_root_try/deploy/install-manifest.sh"
    fi
fi
ok_load_manifest_sh "$MANIFEST_SH"
if [ -n "$ROOT_ARG" ]; then OK_ROOT="$ROOT_ARG"; else OK_ROOT="$OK_GEN_ROOT"; fi
if [ "$OK_SIM" = "1" ]; then OK_SIM_DIR="$OK_ROOT/.sim"; fi
OK_STEP=prepare
ok_rebase_paths
OK_LOG_FILE="$OK_GEN_DEPLOY_LOG"
ok_log INFO "root=$OK_ROOT sim=$OK_SIM"
ok_step_ok prepare

# --- 2. 现状 -----------------------------------------------------------------
ok_step state "读取当前版本"
CUR_SEQ="$(ok_trim "$(ok_read_file "$OK_GEN_SEQ_FILE" || printf '')")"
case "$CUR_SEQ" in ''|*[!0-9]*) CUR_SEQ=0 ;; esac
CUR_TARGET="$(ok_current_target)"
CUR_TARGET="$(printf '%s' "$CUR_TARGET" | sed 's:/*$::')"
ok_log INFO "当前 seq=$CUR_SEQ current=${CUR_TARGET:-none}"
if [ ! -d "$OK_GEN_BACKUP_DIR" ]; then
    ok_die state "$OK_GEN_BACKUP_DIR" "备份目录存在" "缺失（从未成功安装过或已被卸载）" "先正常安装一次" "$OK_EXIT_ROLLBACK"
fi
ok_step_ok state

# --- 3. 选目标 ---------------------------------------------------------------
ok_step select "选择回滚目标"
TARGET=""
if [ "$TARGET_SEQ" != "0" ] && [ -n "$TARGET_SEQ" ]; then
    case "$TARGET_SEQ" in
        *[!0-9]*) ok_die select "--seq" "数字" "实际 '$TARGET_SEQ'" "用十进制版本号" "$OK_EXIT_USAGE" ;;
    esac
    if [ ! -d "$OK_GEN_BACKUP_DIR/$TARGET_SEQ" ]; then
        _avail="$(ls -1 "$OK_GEN_BACKUP_DIR" 2>/dev/null | tr '\n' ' ')"
        ok_die select "$OK_GEN_BACKUP_DIR/$TARGET_SEQ" "存在该版本备份" "不存在（可用: ${_avail:-无}）" "用 tools/rollback.ps1 -List 查看可用版本" "$OK_EXIT_ROLLBACK"
    fi
    TARGET="$TARGET_SEQ"
else
    for _d in $(ls -1 "$OK_GEN_BACKUP_DIR" 2>/dev/null); do
        case "$_d" in
            ''|*[!0-9]*) continue ;;
        esac
        if [ "$_d" -lt "$CUR_SEQ" ]; then
            if [ -z "$TARGET" ] || [ "$_d" -gt "$TARGET" ]; then TARGET="$_d"; fi
        fi
    done
fi
if [ -z "$TARGET" ]; then
    _avail="$(ls -1 "$OK_GEN_BACKUP_DIR" 2>/dev/null | tr '\n' ' ')"
    ok_die select "$OK_GEN_BACKUP_DIR" "存在 < 当前 seq($CUR_SEQ) 的备份" "没有可回滚版本（现有: ${_avail:-无}）" "备份只在升级时生成；无备份时只能重装旧包" "$OK_EXIT_ROLLBACK"
fi
ok_log INFO "回滚目标 seq=$TARGET"
ok_step_ok select

# --- 4. 校验备份完整性 -------------------------------------------------------
ok_step verify "校验备份完整性 backup/$TARGET"
BK="$OK_GEN_BACKUP_DIR/$TARGET"
if [ ! -d "$BK" ]; then
    ok_die verify "$BK" "备份目录存在" "缺失" "重新备份或换目标版本" "$OK_EXIT_ROLLBACK"
fi
if [ "$FORCE" != "1" ] && [ -f "$BK/BACKUP.md5" ]; then
    if ! _out="$( cd "$BK" && md5sum -c BACKUP.md5 2>&1 )"; then
        printf '%s\n' "$_out" | grep -i 'FAILED' | head -n 10
        ok_die verify "$BK/BACKUP.md5" "所有文件校验通过" "存在 FAILED 行（备份损坏）" "换一个更早的备份，或重装该版本安装包" "$OK_EXIT_ROLLBACK"
    fi
    ok_log INFO "备份校验通过（md5sum -c）"
else
    ok_warn "跳过备份完整性校验（--force 或没有 BACKUP.md5）"
fi
ok_step_ok verify

# --- 5. 准备目标版本目录 ------------------------------------------------------
ok_step stage "准备 versions/$TARGET"
TVER="$OK_GEN_VERSIONS_DIR/$TARGET"
if [ -d "$TVER" ]; then
    # 版本目录还在：用备份覆盖，确保内容就是备份快照
    if ! rm -rf "$TVER"; then
        ok_die stage "$TVER" "可清理旧版本目录" "rm -rf 失败" "检查目录权限" "$OK_EXIT_ROLLBACK"
    fi
fi
ok_mkdir_p "$TVER"
if ! cp -a "$BK/." "$TVER/"; then
    ok_die stage "$TVER" "备份可复制" "cp -a 失败" "检查磁盘空间" "$OK_EXIT_ROLLBACK"
fi
rm -f "$TVER/BACKUP.md5" "$TVER/BACKUP.info"
ok_log INFO "版本目录就绪: $TVER"
ok_step_ok stage

# --- 6. 切换 -----------------------------------------------------------------
ok_step switch "原子切换 current -> versions/$TARGET"
if ok_service_active "$OK_GEN_SVC_MAIN_UNIT"; then
    ok_log INFO "停止服务 $OK_GEN_SVC_MAIN_UNIT"
    if ! ok_systemctl stop "$OK_GEN_SVC_MAIN_UNIT"; then
        if ok_service_active "$OK_GEN_SVC_MAIN_UNIT"; then
            ok_die switch "$OK_GEN_SVC_MAIN_UNIT" "服务已停止" "仍 active" "手工 systemctl stop 后重试" "$OK_EXIT_SWITCH"
        fi
        ok_warn "systemctl stop 返回非零但服务已非 active"
    fi
fi
OLD_TARGET="$CUR_TARGET"
ok_link_atomic "$TVER" "$OK_GEN_CURRENT_LINK"
_cur_base="$(printf '%s' "$(ok_current_target)" | sed 's:/*$::' | awk -F/ '{print $NF}')"
if [ "$_cur_base" != "$TARGET" ]; then
    ok_die switch "$OK_GEN_CURRENT_LINK" "current -> $TARGET" "current -> '$_cur_base'" "切换失败；手工检查 $OK_GEN_CURRENT_LINK" "$OK_EXIT_SWITCH"
fi

# abs 文件（systemd unit 等）从版本目录快照恢复到真实位置
restore_abs() {
    _id="$1"; _dst="$2"; _base="$3"; _mode="$4"; _kind="$5"; _mirror="$6"; _required="$7"; _overwrite="$8"; _postact="$9"
    [ "$_base" = "abs" ] || return 0
    _src="$TVER/_abs$_dst"
    [ -f "$_src" ] || return 0
    _tgt="$(ok_dev_path abs "$_dst")"
    ok_mkdir_p "$(dirname "$_tgt")"
    if ! cp -f "$_src" "$_tgt"; then
        ok_die switch "$_tgt" "恢复成功" "cp -f 失败" "检查 /etc 可写性" "$OK_EXIT_SWITCH"
    fi
    ok_perm_set "$_tgt" "$_mode"
    ok_perm_check "$_tgt" "$_mode" "$_base" "$_dst"
    return 0
}
ok_for_each_file restore_abs
ok_step_ok switch

# --- 7. 版本文件 --------------------------------------------------------------
ok_step version "写回 VERSION / seq / last_good_seq"
_BID="$(ok_trim "$(cat "$TVER/.build_id" 2>/dev/null || printf 'unknown')")"
_MSHA="$(ok_trim "$(cat "$TVER/.manifest-sha256" 2>/dev/null || printf 'unknown')")"
_VTXT="product=$OK_GEN_PRODUCT_NAME
product_id=$OK_GEN_PRODUCT_ID
channel=$OK_GEN_CHANNEL
build_id=$_BID
seq=$TARGET
manifest_sha256=$_MSHA
installed_at=$(date '+%Y-%m-%dT%H:%M:%S' 2>/dev/null || printf 'unknown')
installer=deploy-rollback.sh"
if ! printf '%s\n' "$_VTXT" > "$OK_GEN_VERSION_FILE"; then
    ok_die version "$OK_GEN_VERSION_FILE" "写入成功" "写失败" "检查 $OK_ROOT 空间与权限" "$OK_EXIT_VERIFY"
fi
if ! printf '%s\n' "$TARGET" > "$OK_GEN_SEQ_FILE"; then
    ok_die version "$OK_GEN_SEQ_FILE" "写入成功" "写失败" "检查 state 目录" "$OK_EXIT_VERIFY"
fi
_seqback="$(ok_trim "$(cat "$OK_GEN_SEQ_FILE")")"
if [ "$_seqback" != "$TARGET" ]; then
    ok_die version "$OK_GEN_SEQ_FILE" "seq=$TARGET" "回读 $_seqback" "状态写入不一致" "$OK_EXIT_VERIFY"
fi
ok_systemctl daemon-reload || ok_warn "daemon-reload 返回非零（无 systemd 环境可忽略）"
ok_step_ok version

# --- 8. 回滚后自检 ------------------------------------------------------------
rollback_failed() {
    # $1=文件 $2=期望 $3=实际
    # 自检失败：把 current 与 seq 复位到回滚前的版本，明确告知
    ok_warn "回滚后自检失败，尝试复位到回滚前版本（seq=$CUR_SEQ）"
    if [ -n "$OLD_TARGET" ] && [ -d "$OLD_TARGET" ]; then
        if ok_link_atomic "$OLD_TARGET" "$OK_GEN_CURRENT_LINK"; then
            printf '%s\n' "$CUR_SEQ" > "$OK_GEN_SEQ_FILE"
            ok_warn "已复位 current -> $OLD_TARGET（seq=$CUR_SEQ）"
        else
            ok_warn "复位失败！设备处于混合状态，请人工处理：$OK_GEN_CURRENT_LINK"
        fi
    fi
    ok_die selfcheck "$1" "$2" "$3" "回滚目标不可用，已尝试复位；请重装该版本安装包" "$OK_EXIT_SELFCHECK"
}

ok_step selfcheck "回滚后自检"
if [ "$NO_SELFCHECK" = "1" ]; then
    ok_warn "已跳过回滚后自检（--no-selfcheck）"
else
    _curdir="$OK_GEN_CURRENT_LINK"
    if [ "$OK_SIM" = "1" ]; then _curdir="$(ok_current_target)"; fi
    _bin="$_curdir/bin/okamibox"
    if [ ! -f "$_bin" ]; then
        rollback_failed "$_bin" "二进制存在" "目标版本目录里没有 bin/okamibox"
    fi
    set -- $OK_GEN_SELFCHECK_ARGV
    if [ "$OK_SIM" = "1" ] || [ ! -x "$_bin" ]; then
        _out="$(ok_run_timeout "$OK_GEN_SELFCHECK_TIMEOUT" sh "$_bin" "$@" 2>&1)"; _rc=$?
    else
        _out="$(ok_run_timeout "$OK_GEN_SELFCHECK_TIMEOUT" "$_bin" "$@" 2>&1)"; _rc=$?
    fi
    if [ "$_rc" -ne 0 ]; then
        printf '%s\n' "$_out" | tail -n 20
        rollback_failed "$_bin" "自检退出码 0" "退出码 $_rc"
    fi
    ok_log INFO "回滚后自检通过"
fi
ok_step_ok selfcheck

# --- 9. 完成 -----------------------------------------------------------------
ok_step done "收尾"
printf '%s\n' "$TARGET" > "$OK_GEN_LAST_GOOD_SEQ_FILE" || ok_warn "写 last_good_seq 失败"
printf 'ROLLBACK from=%s to=%s at=%s\n' "$CUR_SEQ" "$TARGET" "$(date '+%Y-%m-%dT%H:%M:%S' 2>/dev/null || printf 'unknown')" >> "$OK_GEN_STATE_DIR/deploy.journal"
ok_log INFO "回滚完成: seq $CUR_SEQ -> $TARGET"
printf 'OK-RESULT status=ok rolled_back_to=%s from=%s build_id=%s root=%s current=%s\n' "$TARGET" "$CUR_SEQ" "$_BID" "$OK_ROOT" "$OK_GEN_CURRENT_LINK"
ok_step_ok done
exit 0
