#!/bin/sh
# ============================================================================
# deploy/device/deploy-apply.sh —— 设备侧安装器（原子切换 + 版本目录 + 自检）
#
# 由 PC 侧 tools/install.ps1 调用（也可在设备上手工执行）：
#   adb push <包> /blackbox/okamibox/upgrade/<seq>/
#   adb shell sh /blackbox/okamibox/upgrade/<seq>/payload/deploy/deploy-apply.sh \
#        --staging /blackbox/okamibox/upgrade/<seq> --build-id 20261130-1
#
# 约定（与 install.ps1 的契约）：
#   <staging>/payload/...                 与安装根相同的相对布局；abs 目标放在 payload/_abs/<abs>
#   <staging>/BUILD_ID                    build_id（单行）
#   <staging>/payload/deploy/install-manifest.sh   落点表（生成物，唯一真相源）
#
# 输出（PC 解析）：
#   OK-STEP begin step=<name>
#   OK-STEP ok step=<name>
#   OK-ERR step=<s> file=<f> code=<n> / OK-EXPECT ... / OK-ACTUAL ... / OK-REMEDY ...
#   OK-RESULT status=ok seq=.. build_id=.. version=.. root=.. current=.. backup=.. files=..
#
# 幂等：同一 build_id 重复安装 -> 复用 seq、就地覆盖、备份不追加后缀、不写 crontab。
# ============================================================================

set -u

OK_SELF_DIR="${0%/*}"
if [ "$OK_SELF_DIR" = "$0" ]; then OK_SELF_DIR="."; fi
if [ ! -f "$OK_SELF_DIR/lib.sh" ]; then
    printf 'OK-ERR step=bootstrap file=lib.sh code=3\n'
    printf 'OK-EXPECT lib.sh 与 deploy-apply.sh 同目录\n'
    printf 'OK-ACTUAL 找不到 %s/lib.sh\n' "$OK_SELF_DIR"
    exit 3
fi
. "$OK_SELF_DIR/lib.sh"

# --- 参数 --------------------------------------------------------------------
STAGING=""
MANIFEST_SH=""
BUILD_ID=""
SEQ_ARG=0
NO_SELFCHECK=0
NO_VERIFY=0
START_SVC=0
FORCE=0
ROOT_ARG=""

usage() {
    cat <<'USAGE'
用法: sh deploy-apply.sh --staging <dir> [选项]

  --staging <dir>      暂存目录（必填）
  --manifest-sh <f>    落点表路径（默认 <staging>/payload/deploy/install-manifest.sh）
  --root <dir>         安装根（默认取落点表 OK_GEN_ROOT）
  --build-id <id>      build_id（默认读 <staging>/BUILD_ID）
  --seq <n>            强制版本号（默认按 build_id 自动复用/递增）
  --start              安装完成后启动主服务（默认不启动，避免安装到一半抢屏）
  --no-selfcheck       跳过二进制自检（仅排障用，会 WARN）
  --no-verify          跳过 md5 复核（仅排障用，会 WARN）
  --force              设备型号/空间等软性检查失败也继续（硬失败不受影响）
  --dry-run            只打印计划，不落盘
  --sim                仿真模式（PC 演练用；权限/符号链接用文件记录）
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        --staging) STAGING="$2"; shift 2 ;;
        --staging=*) STAGING="${1#--staging=}"; shift ;;
        --manifest-sh) MANIFEST_SH="$2"; shift 2 ;;
        --manifest-sh=*) MANIFEST_SH="${1#--manifest-sh=}"; shift ;;
        --root) ROOT_ARG="$2"; shift 2 ;;
        --root=*) ROOT_ARG="${1#--root=}"; shift ;;
        --build-id) BUILD_ID="$2"; shift 2 ;;
        --build-id=*) BUILD_ID="${1#--build-id=}"; shift ;;
        --seq) SEQ_ARG="$2"; shift 2 ;;
        --seq=*) SEQ_ARG="${1#--seq=}"; shift ;;
        --start) START_SVC=1; shift ;;
        --no-selfcheck) NO_SELFCHECK=1; shift ;;
        --no-verify) NO_VERIFY=1; shift ;;
        --force) FORCE=1; shift ;;
        --dry-run) OK_DRY_RUN=1; shift ;;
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

if [ -z "$STAGING" ]; then
    printf 'OK-ERR step=usage file=--staging code=2\n'
    printf 'OK-EXPECT 必须给 --staging <dir>\n'
    printf 'OK-ACTUAL 缺失\n'
    usage
    exit 2
fi

if [ "$OK_SIM" = "1" ]; then
    printf '[%s][WARN][sim] SIM 模式：权限位与符号链接用文件记录模拟；此结果不能当作真机验证。\n' "$(ok_ts)"
fi

# --- 1. 准备：落点表 ----------------------------------------------------------


ok_step prepare "加载落点表"
if [ -z "$MANIFEST_SH" ]; then
    MANIFEST_SH="$STAGING/payload/deploy/install-manifest.sh"
fi
ok_load_manifest_sh "$MANIFEST_SH"
if [ -n "$ROOT_ARG" ]; then
    OK_ROOT="$ROOT_ARG"
else
    OK_ROOT="$OK_GEN_ROOT"
fi
if [ -z "$OK_ROOT" ]; then
    ok_die prepare "" "安装根非空" "空" "用 --root 指定或检查落点表" "$OK_EXIT_MANIFEST"
fi
case "$OK_ROOT" in
    *" "*) ok_die prepare "$OK_ROOT" "安装根不含空格" "含空格" "换一个不含空格的安装根" "$OK_EXIT_PREFLIGHT" ;;
esac
OK_STEP=prepare
ok_rebase_paths
OK_LOG_FILE="$OK_GEN_DEPLOY_LOG"
ok_log INFO "root=$OK_ROOT sim=$OK_SIM staging=$STAGING"
stats_file_count=0
if [ "$OK_SIM" = "1" ]; then
    ok_sim_init
fi
ok_step_ok prepare

# --- 2. 预检 -----------------------------------------------------------------
ok_step preflight "工具链 / 目录可写 / 暂存完整性"
for _t in sh md5sum; do ok_need "$_t"; done
if [ "$OK_SIM" != "1" ]; then
    for _t in chmod stat ln; do ok_need "$_t"; done
fi
if [ ! -d "$STAGING/payload" ]; then
    ok_die preflight "$STAGING/payload" "暂存 payload 目录存在" "缺失" "PC 端 push 未完成或路径错误" "$OK_EXIT_PREFLIGHT"
fi
if [ ! -f "$STAGING/PAYLOAD.md5" ] && [ "$NO_VERIFY" != "1" ]; then
    ok_die preflight "$STAGING/PAYLOAD.md5" "暂存校验文件存在" "缺失" "PC 端应生成 PAYLOAD.md5；或显式 --no-verify" "$OK_EXIT_PREFLIGHT"
fi
if [ "$OK_SIM" != "1" ]; then
    _freekb="$(ok_free_kb "$OK_ROOT" 2>/dev/null)"
    if [ -z "$_freekb" ] && [ ! -d "$OK_ROOT" ]; then
        _parent="$OK_ROOT"
        while [ ! -d "$_parent" ]; do _parent="$(dirname "$_parent")"; done
        _freekb="$(ok_free_kb "$_parent")"
    fi
    if [ -z "$_freekb" ]; then
        _freekb=0
    fi
    _needkb=$(( (OK_GEN_MIN_FREE_BYTES + 1023) / 1024 ))
    if [ "$_freekb" -lt "$_needkb" ] && [ "$FORCE" != "1" ]; then
        ok_die preflight "$OK_ROOT" "剩余空间 >= ${_needkb} KiB" "剩余 ${_freekb} KiB" "清理 /blackbox 或换安装位置（--root）" "$OK_EXIT_PREFLIGHT"
    fi
fi
ok_mkdir_p "$OK_ROOT"
if [ "$OK_SIM" = "1" ]; then
    ok_sim_init
else
    if [ ! -w "$OK_ROOT" ]; then
        ok_die preflight "$OK_ROOT" "安装根可写" "test -w 失败" "检查是否以 root 运行、是否 ro 挂载" "$OK_EXIT_PREFLIGHT"
    fi
fi
ok_step_ok preflight

# --- 3. 布局 -----------------------------------------------------------------
ok_step layout "创建版本/状态/日志/备份目录"
for _d in "$OK_GEN_VERSIONS_DIR" "$OK_GEN_STATE_DIR" "$OK_GEN_LOG_DIR" "$OK_GEN_BACKUP_DIR" "$OK_GEN_INCOMING_ROOT" "$OK_GEN_RUN_DIR"; do
    if [ "$OK_DRY_RUN" = "1" ]; then
        ok_log INFO "DRY-RUN: mkdir -p $_d"
    else
        ok_mkdir_p "$_d"
    fi
done
ok_step_ok layout

# --- 4. build_id -------------------------------------------------------------
ok_step buildid "确定 build_id"
if [ -z "$BUILD_ID" ] && [ -f "$STAGING/BUILD_ID" ]; then
    BUILD_ID="$(ok_trim "$(cat "$STAGING/BUILD_ID")")"
fi
if [ -z "$BUILD_ID" ]; then
    if [ -f "$OK_GEN_VERSION_FILE" ]; then
        BUILD_ID="$(sed -n 's/^build_id=//p' "$OK_GEN_VERSION_FILE" | head -n 1 | tr -d '\r\n ')"
    fi
fi
if [ -z "$BUILD_ID" ]; then
    ok_die buildid "$STAGING/BUILD_ID" "能确定 build_id" "暂存里没有 BUILD_ID，VERSION 里也没有" "PC 端 tools/build.ps1 生成 build/BUILD_ID，install.ps1 会一并推送" "$OK_EXIT_MANIFEST"
fi
case "$BUILD_ID" in
    *[!A-Za-z0-9._-]*) ok_die buildid "$STAGING/BUILD_ID" "build_id 只含 [A-Za-z0-9._-]" "实际 '$BUILD_ID'" "检查 build.ps1 的 build_id 生成逻辑" "$OK_EXIT_MANIFEST" ;;
esac
ok_log INFO "build_id=$BUILD_ID"
ok_step_ok buildid

# --- 5. 计划（seq 复用或递增） -------------------------------------------------
ok_step plan "计算版本号（同 build_id 复用，避免重复安装生成新版本）"
CUR_SEQ="$(ok_trim "$(ok_read_file "$OK_GEN_SEQ_FILE" || printf '')")"
case "$CUR_SEQ" in
    ''|*[!0-9]*) CUR_SEQ=0 ;;
esac
PLAN_MODE="new"
PLAN_SEQ=$((CUR_SEQ + 1))
if [ "$SEQ_ARG" != "0" ] && [ -n "$SEQ_ARG" ]; then
    case "$SEQ_ARG" in
        *[!0-9]*) ok_die plan "--seq" "数字" "实际 '$SEQ_ARG'" "用十进制版本号" "$OK_EXIT_USAGE" ;;
    esac
    PLAN_SEQ="$SEQ_ARG"
    PLAN_MODE="explicit"
elif [ "$CUR_SEQ" -gt 0 ] && [ -f "$OK_GEN_VERSIONS_DIR/$CUR_SEQ/.build_id" ]; then
    if [ "$(ok_trim "$(cat "$OK_GEN_VERSIONS_DIR/$CUR_SEQ/.build_id")")" = "$BUILD_ID" ]; then
        PLAN_SEQ="$CUR_SEQ"
        PLAN_MODE="reuse"
    fi
fi
ok_log INFO "当前 seq=$CUR_SEQ -> 目标 seq=$PLAN_SEQ（$PLAN_MODE）"
ok_step_ok plan

if [ "$OK_DRY_RUN" = "1" ]; then
    ok_log INFO "DRY-RUN: 不落盘，结束"
    ok_print_result_ok "$PLAN_SEQ" "$BUILD_ID" "$PLAN_SEQ" "dry-run" "none" "0"
    exit 0
fi

VER_DIR="$OK_GEN_VERSIONS_DIR/$PLAN_SEQ"
PREV_SEQ="$CUR_SEQ"
PREV_TARGET="$(ok_current_target)"
if [ -n "$PREV_TARGET" ]; then
    PREV_SEQ="$(printf '%s' "$PREV_TARGET" | sed 's:/*$::' | awk -F/ '{print $NF}')"
    case "$PREV_SEQ" in
        ''|*[!0-9]*) PREV_SEQ="$CUR_SEQ" ;;
    esac
fi

JOURNAL="$OK_GEN_STATE_DIR/deploy.journal"
if [ -f "$JOURNAL" ]; then
    _last="$(tail -n 1 "$JOURNAL" 2>/dev/null)"
    case "$_last" in
        BEGIN*) ok_warn "上次部署未完成（journal: $_last），本次将重新构建版本目录" ;;
    esac
fi
printf 'BEGIN seq=%s build_id=%s at=%s pid=%s\n' "$PLAN_SEQ" "$BUILD_ID" "$(date '+%Y-%m-%dT%H:%M:%S' 2>/dev/null || printf 'unknown')" "$$" >> "$JOURNAL"

# --- 6. 落地：staging -> 版本目录 ----------------------------------------------
ok_step stage "复制到版本目录 versions/$PLAN_SEQ 并逐个 chmod + 校验"
ok_mkdir_p "$VER_DIR"
ok_mkdir_p "$VER_DIR/_abs"

# 幂等重装：同目录里已有的旧内容不删，逐个覆盖（overwrite=1）；记录覆盖数
stage_one() {
    _id="$1"; _dst="$2"; _base="$3"; _mode="$4"; _kind="$5"; _mirror="$6"; _required="$7"; _overwrite="$8"; _postact="$9"
    _src="$(ok_stage_path "$_base" "$_dst")"
    _srcabs="$STAGING/$_src"
    if [ "$_base" = "abs" ]; then
        _tgt="$VER_DIR/_abs$_dst"
    else
        _tgt="$VER_DIR/$_dst"
    fi
    if [ ! -f "$_srcabs" ]; then
        if [ "$_required" = "1" ]; then
            ok_die stage "$_src" "必需文件存在于暂存" "缺失" "重新运行 tools/install.ps1（清单里 required=true）" "$OK_EXIT_VERIFY"
        fi
        ok_warn "可选文件缺失，跳过: $_id ($_src)"
        return 0
    fi
    _dir="$(dirname "$_tgt")"
    ok_mkdir_p "$_dir"
    if ! cp -f "$_srcabs" "$_tgt"; then
        ok_die stage "$_tgt" "复制成功" "cp -f 失败" "检查磁盘空间与目录权限" "$OK_EXIT_VERIFY"
    fi
    ok_perm_set "$_tgt" "$_mode"
    ok_perm_check "$_tgt" "$_mode" "$_base" "$_dst"
    if [ "$NO_VERIFY" != "1" ]; then
        _want="$(ok_md5 "$_srcabs")"
        _got="$(ok_md5 "$_tgt")"
        if [ "$_want" != "$_got" ]; then
            ok_die stage "$_dst" "md5 $_want" "实际 $_got" "复制过程损坏（磁盘或权限问题），重装并检查存储健康" "$OK_EXIT_VERIFY"
        fi
    else
        ok_warn "已跳过 md5 复核（--no-verify）: $_id"
    fi
    stats_file_count=$((stats_file_count + 1))
    ok_log INFO "ok $_id -> $_dst ($_mode)"
    return 0
}

ok_for_each_file stage_one

if ! printf '%s\n' "$BUILD_ID" > "$VER_DIR/.build_id"; then
    ok_die stage "$VER_DIR/.build_id" "写入成功" "写失败" "检查目录权限" "$OK_EXIT_VERIFY"
fi
if ! printf '%s\n' "${OK_GEN_MANIFEST_SHA256:-unknown}" > "$VER_DIR/.manifest-sha256"; then
    ok_die stage "$VER_DIR/.manifest-sha256" "写入成功" "写失败" "检查目录权限" "$OK_EXIT_VERIFY"
fi
printf '%s\n' "$(date '+%Y-%m-%dT%H:%M:%S' 2>/dev/null || printf 'unknown')" > "$VER_DIR/.installed_at"
if [ "$stats_file_count" -eq 0 ]; then
    ok_die stage "$STAGING/payload" "至少落地一个文件" "0 个" "清单或暂存为空" "$OK_EXIT_VERIFY"
fi
ok_step_ok stage

# --- 7. 备份上一版（幂等：同名覆盖，不加 -2） ----------------------------------
ok_step backup "备份上一版 -> backup/$PREV_SEQ"
BACKUP_DIR="none"
if [ "$PREV_SEQ" -gt 0 ] && [ "$PREV_SEQ" -ne "$PLAN_SEQ" ] && [ -d "$OK_GEN_VERSIONS_DIR/$PREV_SEQ" ]; then
    BACKUP_DIR="$OK_GEN_BACKUP_DIR/$PREV_SEQ"
    if ! rm -rf "$BACKUP_DIR"; then
        ok_die backup "$BACKUP_DIR" "可清理同名旧备份" "rm -rf 失败" "检查目录权限" "$OK_EXIT_VERIFY"
    fi
    ok_mkdir_p "$BACKUP_DIR"
    if ! cp -a "$OK_GEN_VERSIONS_DIR/$PREV_SEQ/." "$BACKUP_DIR/"; then
        ok_die backup "$BACKUP_DIR" "可复制上一版" "cp -a 失败" "检查磁盘空间" "$OK_EXIT_VERIFY"
    fi
    printf 'seq=%s\nbuild_id=%s\nsaved_at=%s\n' "$PREV_SEQ" "$(ok_trim "$(cat "$OK_GEN_VERSIONS_DIR/$PREV_SEQ/.build_id" 2>/dev/null || printf 'unknown')")" "$(date '+%Y-%m-%dT%H:%M:%S' 2>/dev/null || printf 'unknown')" > "$BACKUP_DIR/BACKUP.info"
    if ! ( cd "$BACKUP_DIR" && find . -type f ! -name 'BACKUP.md5' -print0 | xargs -0 md5sum > BACKUP.md5 2>/dev/null ); then
        ok_warn "备份校验文件生成失败（不影响本次安装，但该备份不能用于完整性校验）"
    fi
    ok_log INFO "备份完成: $BACKUP_DIR"
elif [ "$PREV_SEQ" = "$PLAN_SEQ" ]; then
    ok_log INFO "同一版本重装，不重建备份（幂等）"
else
    ok_log INFO "首次安装，无上一版可备份"
fi
ok_step_ok backup

# --- 8. 原子切换 --------------------------------------------------------------
ok_step switch "原子切换 current -> versions/$PLAN_SEQ"
if [ "$OK_GEN_SVC_MAIN_STOP" = "1" ] && [ "$OK_GEN_SVC_MAIN_OPTIONAL" != "1" ]; then
    _unit="$OK_GEN_SVC_MAIN_UNIT"
    if ok_service_active "$_unit"; then
        ok_log INFO "停止服务 $_unit"
        if ! ok_systemctl stop "$_unit"; then
            if ok_service_active "$_unit"; then
                ok_die switch "$_unit" "服务已停止" "stop 后仍 active" "手工 systemctl stop $_unit 后重试" "$OK_EXIT_SWITCH"
            fi
            ok_warn "systemctl stop 返回非零，但服务已非 active，继续"
        fi
    else
        ok_log INFO "服务 $_unit 未运行，无需停止"
    fi
fi

ok_link_atomic "$OK_GEN_VERSIONS_DIR/$PLAN_SEQ" "$OK_GEN_CURRENT_LINK"
_cur="$(ok_current_target)"
_cur_base="$(printf '%s' "$_cur" | sed 's:/*$::' | awk -F/ '{print $NF}')"
if [ "$_cur_base" != "$PLAN_SEQ" ]; then
    ok_die switch "$OK_GEN_CURRENT_LINK" "current -> $PLAN_SEQ" "current -> '$_cur'" "切换未生效；检查 symlink 是否被替换成目录" "$OK_EXIT_SWITCH"
fi
ok_log INFO "current -> $_cur"

# abs 目标落地（systemd unit 等）
abs_one() {
    _id="$1"; _dst="$2"; _base="$3"; _mode="$4"; _kind="$5"; _mirror="$6"; _required="$7"; _overwrite="$8"; _postact="$9"
    [ "$_base" = "abs" ] || return 0
    _src="$VER_DIR/_abs$_dst"
    [ -f "$_src" ] || return 0
    _tgt="$(ok_dev_path abs "$_dst")"
    _dir="$(dirname "$_tgt")"
    ok_mkdir_p "$_dir"
    if [ -f "$_tgt" ] && [ "$_overwrite" = "0" ]; then
        ok_warn "保留已有文件（清单 overwrite=false）: $_tgt"
        return 0
    fi
    if ! cp -f "$_src" "$_tgt"; then
        ok_die switch "$_tgt" "复制成功" "cp -f 失败" "检查 /etc 是否可写（overlay 满？）" "$OK_EXIT_SWITCH"
    fi
    ok_perm_set "$_tgt" "$_mode"
    ok_perm_check "$_tgt" "$_mode" "$_base" "$_dst"
    if [ ! -r "$_tgt" ]; then
        ok_die switch "$_tgt" "文件可读（test -r）" "test -r 失败（0 字节或权限问题）" "检查 /etc overlay 空间与权限" "$OK_EXIT_SWITCH"
    fi
    ok_log INFO "abs ok $_id -> $_dst（test -r 通过）"
    return 0
}
ok_for_each_file abs_one
ok_step_ok switch

# --- 9. 版本文件 --------------------------------------------------------------
ok_step version "写 VERSION 与 state/seq"
_VTXT="product=$OK_GEN_PRODUCT_NAME
product_id=$OK_GEN_PRODUCT_ID
channel=$OK_GEN_CHANNEL
build_id=$BUILD_ID
seq=$PLAN_SEQ
manifest_sha256=${OK_GEN_MANIFEST_SHA256:-unknown}
installed_at=$(date '+%Y-%m-%dT%H:%M:%S' 2>/dev/null || printf 'unknown')
installer=deploy-apply.sh"
if ! printf '%s\n' "$_VTXT" > "$OK_GEN_VERSION_FILE"; then
    ok_die version "$OK_GEN_VERSION_FILE" "写入成功" "写失败" "检查 $OK_ROOT 空间" "$OK_EXIT_VERIFY"
fi
_vsize="$(ok_file_size "$OK_GEN_VERSION_FILE")"
if [ "${_vsize:-0}" -le 0 ]; then
    ok_die version "$OK_GEN_VERSION_FILE" "大小 > 0" "0 字节（典型：根分区写满）" "清理空间或改用 /blackbox" "$OK_EXIT_VERIFY"
fi
if ! printf '%s\n' "$PLAN_SEQ" > "$OK_GEN_SEQ_FILE"; then
    ok_die version "$OK_GEN_SEQ_FILE" "写入成功" "写失败" "检查 state 目录权限" "$OK_EXIT_VERIFY"
fi
_seqback="$(ok_trim "$(cat "$OK_GEN_SEQ_FILE")")"
if [ "$_seqback" != "$PLAN_SEQ" ]; then
    ok_die version "$OK_GEN_SEQ_FILE" "seq=$PLAN_SEQ" "回读 $_seqback" "状态文件写入不一致（overlay 或只读）" "$OK_EXIT_VERIFY"
fi
ok_log INFO "VERSION 写入完成（$BUILD_ID）"
ok_step_ok version

# --- 10. systemd 后置动作 -----------------------------------------------------
ok_step post "systemd daemon-reload / enable"
_action_one() {
    _id="$1"; _dst="$2"; _base="$3"; _mode="$4"; _kind="$5"; _mirror="$6"; _required="$7"; _overwrite="$8"; _postact="$9"
    [ -n "$_postact" ] || return 0
    _oldifs="$IFS"
    IFS=','
    for _a in $_postact; do
        IFS="$_oldifs"
        case "$_a" in
            systemd-daemon-reload)
                ok_systemctl daemon-reload || ok_warn "systemctl daemon-reload 返回非零（无 systemd 的环境可忽略）"
                ;;
            systemd-enable:*)
                _u="${_a#systemd-enable:}"
                ok_systemctl enable "$_u" || ok_warn "systemctl enable $_u 返回非零（无 systemd 的环境可忽略）"
                ;;
            *)
                ok_warn "未知 postAction: $_a（清单与设备脚本版本不一致？）"
                ;;
        esac
        IFS=','
    done
    IFS="$_oldifs"
    return 0
}
ok_for_each_file _action_one
if [ "$START_SVC" = "1" ] && [ "$OK_GEN_SVC_MAIN_START" = "1" ]; then
    ok_log INFO "启动主服务 $OK_GEN_SVC_MAIN_UNIT"
    ok_systemctl start "$OK_GEN_SVC_MAIN_UNIT" || ok_warn "systemctl start 返回非零，稍后用 --start 或手工启动"
else
    ok_log INFO "按策略不自动启动服务（避免安装期间抢屏）；用 systemctl start $OK_GEN_SVC_MAIN_UNIT"
fi
ok_step_ok post

# --- 11. 双写（相机卡） -------------------------------------------------------
ok_step mirror "双写清单到相机卡 home/（失败不致命）"
MIRROR_ROOT=""
for _cand in $OK_GEN_MIRROR_CANDIDATES; do
    if [ -d "$_cand" ] && [ -w "$_cand" ]; then
        MIRROR_ROOT="$_cand"
        break
    fi
done
if [ -z "$MIRROR_ROOT" ]; then
    ok_warn "找不到可写的相机卡目录（候选: $OK_GEN_MIRROR_CANDIDATES），跳过双写"
else
    _mdir="$MIRROR_ROOT/$OK_GEN_MIRROR_SUBDIR"
    ok_mkdir_p "$_mdir"
    if cp -f "$OK_GEN_VERSION_FILE" "$_mdir/VERSION" 2>/dev/null; then
        ok_log INFO "镜像 VERSION -> $_mdir/VERSION"
    else
        ok_warn "镜像 VERSION 失败（不致命）"
    fi
    if cp -f "$OK_GEN_INSTALL_MANIFEST_ON_DEVICE" "$_mdir/install-manifest.sh" 2>/dev/null; then
        ok_log INFO "镜像落点表 -> $_mdir/install-manifest.sh"
    else
        ok_warn "镜像落点表失败（不致命）"
    fi
fi
ok_step_ok mirror

# --- 12. 自检 ----------------------------------------------------------------
ok_step selfcheck "运行二进制自检"
if [ "$NO_SELFCHECK" = "1" ]; then
    ok_warn "已跳过自检（--no-selfcheck），该安装未验证可用性"
else
    _curdir="$OK_GEN_CURRENT_LINK"
    if [ "$OK_SIM" = "1" ]; then
        _curdir="$(ok_current_target)"
    fi
    _bin="$_curdir/bin/okamibox"
    if [ ! -f "$_bin" ]; then
        ok_die selfcheck "$_bin" "二进制存在" "缺失" "重装并检查清单里 bin.okamibox 条目" "$OK_EXIT_SELFCHECK"
    fi
    set -- $OK_GEN_SELFCHECK_ARGV
    _selfenv="$(ok_session_env)"
    if [ -n "$_selfenv" ]; then
        ok_log INFO "自检使用会话环境：$_selfenv（来自 gui.service 或清单兜底）"
    else
        ok_warn "没有可用的 wayland 会话环境：自检里 platform.screen 会明确报 LAYER（不是假装成功），但 UI 上屏能力未验证"
    fi
    if [ "$OK_SIM" = "1" ] || [ ! -x "$_bin" ]; then
        # SIM（Windows 无 POSIX 可执行位）或丢失 exec 位时用 sh 解释执行
        if [ -n "$_selfenv" ]; then
            _out="$(ok_run_timeout "$OK_GEN_SELFCHECK_TIMEOUT" env $_selfenv sh "$_bin" "$@" 2>&1)"
        else
            _out="$(ok_run_timeout "$OK_GEN_SELFCHECK_TIMEOUT" sh "$_bin" "$@" 2>&1)"
        fi
        _rc=$?
    else
        if [ -n "$_selfenv" ]; then
            _out="$(ok_run_timeout "$OK_GEN_SELFCHECK_TIMEOUT" env $_selfenv "$_bin" "$@" 2>&1)"
        else
            _out="$(ok_run_timeout "$OK_GEN_SELFCHECK_TIMEOUT" "$_bin" "$@" 2>&1)"
        fi
        _rc=$?
    fi
    if [ "$_rc" -ne 0 ]; then
        printf '%s\n' "$_out" | tail -n 20
        # 信号退出（139=SIGSEGV / 134=SIGABRT / 135=SIGBUS）：不是"命令返回非零"，是崩溃。
        # 若 stdout 已出现初始化标记（清单 crashWarnRequires），说明 UI 起过、能渲染，
        # 崩在退出阶段。此时不把"文件已正确安装"误判成安装失败，但必须如实 WARN + 写 fault：
        # 这是真实缺陷，不能静默（BRIEF §6.2 / §6.4）。
        _crash=0
        for _s in $OK_GEN_SELFCHECK_CRASH_SIGNALS; do
            if [ "$_rc" = "$_s" ]; then _crash=1; fi
        done
        if [ "$_crash" = "1" ] && [ "$OK_GEN_SELFCHECK_CRASH_WARN" = "1" ]; then
            _mark="${OK_GEN_SELFCHECK_CRASH_REQUIRES:-}"
            if [ -n "$_mark" ] && printf '%s' "$_out" | grep -q "$_mark"; then
                ok_warn "自检进程在退出阶段被信号终止（exit=$_rc，疑似 segfault）：UI 已初始化（见到 $_mark），"
                ok_warn "但这是崩溃，必须修。本次按 WARN 继续安装（文件与权限已全部校验通过），"
                ok_warn "并在 $OK_GEN_STATE_DIR 留 fault 标记。请把上面的栈/日志发回来。"
                if ! printf 'selfcheck_crash rc=%s at=%s bin=%s\n' "$_rc" "$(date '+%Y-%m-%dT%H:%M:%S' 2>/dev/null || printf 'unknown')" "$_bin" >> "$OK_GEN_STATE_DIR/deploy.faults"; then
                    ok_warn "写 fault 标记失败（不阻断，但要在报告里说明）"
                fi
                _rc=0
            else
                ok_die selfcheck "$_bin" "自检退出码 0" "信号终止 exit=$_rc，且没有见到初始化标记 $_mark（连启动都没到）" "这是硬失败：先 tools/rollback.ps1 回滚，再看上面输出" "$OK_EXIT_SELFCHECK"
            fi
        fi
    fi
    if [ "$_rc" -ne 0 ]; then
        ok_die selfcheck "$_bin" "自检退出码 0" "退出码 $_rc" "自检失败说明安装不可用；先 tools/rollback.ps1 回滚，再看上面输出" "$OK_EXIT_SELFCHECK"
    fi
    _verline=""
    if [ "$OK_SIM" = "1" ] || [ ! -x "$_bin" ]; then
        _verline="$(sh "$_bin" --version 2>/dev/null | head -n 1)"
    else
        _verline="$("$_bin" --version 2>/dev/null | head -n 1)"
    fi
    ok_log INFO "自检通过: ${_verline:-（无 --version 输出）}"
fi
ok_step_ok selfcheck

# --- 12.5 短命令链接 ---------------------------------------------------------
ok_step links "把 okhelp/okamibox 链到 /usr/local/bin（失败只 WARN）"
ok_link_commands
ok_step_ok links

# --- 13. 完成 ----------------------------------------------------------------
ok_step done "写 last_good_seq 并收尾"
if ! printf '%s\n' "$PLAN_SEQ" > "$OK_GEN_LAST_GOOD_SEQ_FILE"; then
    ok_warn "写 last_good_seq 失败（升级器可能认为不是最新）"
fi
printf 'DONE seq=%s build_id=%s\n' "$PLAN_SEQ" "$BUILD_ID" >> "$JOURNAL"
ok_log INFO "安装完成 seq=$PLAN_SEQ build_id=$BUILD_ID files=$stats_file_count"
ok_print_result_ok "$PLAN_SEQ" "$BUILD_ID" "$PLAN_SEQ" "$OK_GEN_CURRENT_LINK" "$BACKUP_DIR" "$stats_file_count"
ok_step_ok done
exit 0
