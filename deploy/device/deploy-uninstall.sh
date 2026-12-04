#!/bin/sh
# ============================================================================
# deploy/device/deploy-uninstall.sh —— 设备侧卸载
#
#   sh deploy-uninstall.sh [--root <dir>] [--purge] [--keep-backup] [--sim]
#
# 默认：停服务 + disable + 删 systemd unit + 删 current/versions/bin/deploy，
#       保留 state/log/backup（便于复装与排障）。
# --purge：连整个安装根一起删（含备份）。**不可逆**，PC 侧会二次确认。
# ============================================================================

set -u

OK_SELF_DIR="${0%/*}"
if [ "$OK_SELF_DIR" = "$0" ]; then OK_SELF_DIR="."; fi
if [ ! -f "$OK_SELF_DIR/lib.sh" ]; then
    printf 'OK-ERR step=bootstrap file=lib.sh code=3\n'
    printf 'OK-EXPECT lib.sh 与 deploy-uninstall.sh 同目录\n'
    printf 'OK-ACTUAL 找不到 %s/lib.sh\n' "$OK_SELF_DIR"
    exit 3
fi
. "$OK_SELF_DIR/lib.sh"

ROOT_ARG=""
MANIFEST_SH=""
PURGE=0

usage() {
    cat <<'USAGE'
用法: sh deploy-uninstall.sh [选项]
  --root <dir>        安装根
  --manifest-sh <f>   落点表
  --purge             删除整个安装根（含备份、状态、日志），不可逆
  --sim               仿真模式
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        --root) ROOT_ARG="$2"; shift 2 ;;
        --root=*) ROOT_ARG="${1#--root=}"; shift ;;
        --manifest-sh) MANIFEST_SH="$2"; shift 2 ;;
        --manifest-sh=*) MANIFEST_SH="${1#--manifest-sh=}"; shift ;;
        --purge) PURGE=1; shift ;;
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
ok_log INFO "root=$OK_ROOT purge=$PURGE"
ok_step_ok prepare

ok_step stop "停止并禁用服务"
if ok_service_active "$OK_GEN_SVC_MAIN_UNIT"; then
    if ! ok_systemctl stop "$OK_GEN_SVC_MAIN_UNIT"; then
        if ok_service_active "$OK_GEN_SVC_MAIN_UNIT"; then
            ok_die stop "$OK_GEN_SVC_MAIN_UNIT" "服务停止" "仍 active" "手工 systemctl stop 后重试" "$OK_EXIT_SWITCH"
        fi
    fi
fi
ok_systemctl disable "$OK_GEN_SVC_MAIN_UNIT" || ok_warn "disable 返回非零（可能本来就未启用）"
if [ "${OK_GEN_SVC_WATCHDOG_UNIT:-}" != "" ]; then
    ok_systemctl stop "$OK_GEN_SVC_WATCHDOG_UNIT" || ok_warn "停止看门狗返回非零（可能未运行）"
    ok_systemctl disable "$OK_GEN_SVC_WATCHDOG_UNIT" || ok_warn "禁用看门狗返回非零"
fi
ok_step_ok stop

ok_step units "删除已安装的 systemd unit（仅清单里声明为 systemd 的）"
remove_unit() {
    _id="$1"; _dst="$2"; _base="$3"; _mode="$4"; _kind="$5"; _mirror="$6"; _required="$7"; _overwrite="$8"; _postact="$9"
    [ "$_kind" = "systemd" ] || return 0
    [ "$_base" = "abs" ] || return 0
    _tgt="$(ok_dev_path abs "$_dst")"
    if [ -f "$_tgt" ]; then
        if ! rm -f "$_tgt"; then
            ok_die units "$_tgt" "可删除" "rm 失败" "检查 /etc 权限" "$OK_EXIT_SWITCH"
        fi
        ok_log INFO "已删除 $_tgt"
    else
        ok_log INFO "不存在，跳过 $_tgt"
    fi
    return 0
}
ok_for_each_file remove_unit
ok_systemctl daemon-reload || ok_warn "daemon-reload 返回非零"
ok_step_ok units

ok_step files "删除版本目录与 current 链接"
if [ -L "$OK_GEN_CURRENT_LINK" ]; then
    rm -f "$OK_GEN_CURRENT_LINK" || ok_die files "$OK_GEN_CURRENT_LINK" "可删除" "rm 失败" "检查权限" "$OK_EXIT_SWITCH"
fi
if [ -d "$OK_GEN_VERSIONS_DIR" ]; then
    rm -rf "$OK_GEN_VERSIONS_DIR" || ok_die files "$OK_GEN_VERSIONS_DIR" "可删除" "rm -rf 失败" "检查权限" "$OK_EXIT_SWITCH"
fi
for _p in "$OK_ROOT/bin" "$OK_ROOT/deploy"; do
    if [ -d "$_p" ]; then
        rm -rf "$_p" || ok_die files "$_p" "可删除" "rm -rf 失败" "检查权限" "$OK_EXIT_SWITCH"
    fi
done
for _f in "$OK_GEN_VERSION_FILE"; do
    if [ -f "$_f" ]; then rm -f "$_f" || ok_warn "删除 $_f 失败"; fi
done
if [ -f "$OK_GEN_SEQ_FILE" ]; then
    printf '0\n' > "$OK_GEN_SEQ_FILE" || ok_warn "重置 seq 失败"
fi
ok_step_ok files

if [ "$PURGE" = "1" ]; then
    ok_step purge "删除整个安装根（不可逆）"
    if ! rm -rf "$OK_ROOT"; then
        ok_die purge "$OK_ROOT" "可删除" "rm -rf 失败" "检查是否有进程占用或权限问题" "$OK_EXIT_SWITCH"
    fi
    ok_log INFO "已删除 $OK_ROOT"
    ok_step_ok purge
else
    ok_log INFO "保留 state/log/backup（如需彻底清除，加 --purge）"
fi

ok_step done "完成"
ok_log INFO "卸载完成"
printf 'OK-RESULT status=ok action=uninstall root=%s purge=%s\n' "$OK_ROOT" "$PURGE"
ok_step_ok done
exit 0
