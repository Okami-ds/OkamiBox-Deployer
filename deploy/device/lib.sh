#!/bin/sh
# ============================================================================
# OkamiBox 设备侧部署公共库（POSIX sh：busybox ash / dash / bash 均可）
#
# 被 deploy-apply.sh / deploy-rollback.sh / deploy-uninstall.sh source。
# 规则（docs/00-BRIEF.md §6、docs/13-CODING.md shell 规范）：
#   * 禁止 `|| true`、禁止裸 `pkill -f`、禁止把错误吞掉；
#   * 每个失败都必须打印「哪一步 / 哪个文件 / 期望 / 实际 / 怎么自愈」；
#   * 机器可解析行（OK-STEP / OK-ERR / OK-RESULT）保持 ASCII，人类可读内容单独成行。
#
# SIM 模式（OKAMIBOX_SIM=1）：仅在 PC 上演练用。Windows 没有 POSIX 权限位与符号链接，
# 因此权限记录与 current 指针改为文件记录。**SIM 通过不等于真机通过**，真机必须再跑一次。
# ============================================================================

OK_EXIT_OK=0
OK_EXIT_USAGE=2
OK_EXIT_MANIFEST=3
OK_EXIT_PREFLIGHT=4
OK_EXIT_VERIFY=5
OK_EXIT_SWITCH=6
OK_EXIT_SELFCHECK=7
OK_EXIT_ROLLBACK=8

OK_SIM="${OKAMIBOX_SIM:-0}"
OK_STEP="${OK_STEP:-init}"
OK_LOG_FILE="${OK_LOG_FILE:-}"
OK_DRY_RUN="${OK_DRY_RUN:-0}"
OK_ROOT="${OK_ROOT:-}"
OK_SIM_DIR="${OK_SIM_DIR:-}"

ok_ts() { date '+%H:%M:%S' 2>/dev/null || printf '??:??:??'; }

ok_log_file_write() {
    [ -n "$OK_LOG_FILE" ] || return 0
    # 日志目录还没建好时静默跳过（这是唯一允许"不报错"的地方：日志不能反过来阻断安装）
    if [ ! -d "${OK_LOG_FILE%/*}" ]; then return 0; fi
    if ! printf '%s [%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || printf 'unknown')" "$1" "$2" >> "$OK_LOG_FILE" 2>/dev/null; then
        return 0
    fi
    return 0
}

ok_log() {
    _lvl="$1"
    shift
    printf '[%s][%s][%s] %s\n' "$(ok_ts)" "$_lvl" "$OK_STEP" "$*"
    ok_log_file_write "$_lvl" "$*"
}

ok_warn() { ok_log WARN "$*"; }

ok_step() {
    OK_STEP="$1"
    if [ $# -gt 1 ]; then
        ok_log STEP "$2"
    else
        ok_log STEP "== $1 =="
    fi
    printf 'OK-STEP begin step=%s\n' "$1"
}

ok_step_ok() {
    printf 'OK-STEP ok step=%s\n' "${1:-$OK_STEP}"
}

# ok_die <step> <file> <expect> <actual> <remedy> <exitcode>
ok_die() {
    _step="$1"; _file="$2"; _expect="$3"; _actual="$4"; _remedy="$5"; _code="${6:-1}"
    printf '[%s][ERROR][%s] 失败\n' "$(ok_ts)" "$_step"
    printf 'OK-ERR step=%s file=%s code=%s\n' "$_step" "$_file" "$_code"
    printf 'OK-EXPECT %s\n' "$_expect"
    printf 'OK-ACTUAL %s\n' "$_actual"
    printf 'OK-REMEDY %s\n' "$_remedy"
    ok_log_file_write ERROR "[$_step] file=$_file expect=$_expect actual=$_actual remedy=$_remedy code=$_code"
    exit "$_code"
}

ok_need() {
    if ! command -v "$1" >/dev/null 2>&1; then
        ok_die preflight.tools "$1" "命令 $1 可用" "command -v $1 失败（PATH 里没有）" "busybox 未提供该 applet 或系统被裁剪，先补齐再装" "$OK_EXIT_PREFLIGHT"
    fi
}

ok_has() { command -v "$1" >/dev/null 2>&1; }

ok_mkdir_p() {
    if ! mkdir -p "$1" 2>/dev/null; then
        ok_die "$OK_STEP" "$1" "目录可创建" "mkdir -p 失败（只读挂载或权限不足）" "检查挂载是否 ro / 用 root 执行" "$OK_EXIT_PREFLIGHT"
    fi
}

ok_trim() { printf '%s' "$1" | tr -d '\r\n\t '; }

ok_read_file() {
    [ -f "$1" ] || return 1
    cat "$1" 2>/dev/null
}

# ok_dev_path <base> <dst> —— base=root|abs
ok_dev_path() {
    _base="$1"; _dst="$2"
    case "$_base" in
        abs)
            if [ "$OK_SIM" = "1" ]; then
                printf '%s/_abs%s' "$OK_ROOT" "$_dst"
            else
                printf '%s' "$_dst"
            fi
            ;;
        *)
            printf '%s/%s' "$OK_ROOT" "$_dst"
            ;;
    esac
}

# ok_stage_path <base> <dst> —— staging 里 payload 的相对路径
ok_stage_path() {
    _base="$1"; _dst="$2"
    case "$_base" in
        abs) printf 'payload/_abs%s' "$_dst" ;;
        *)   printf 'payload/%s' "$_dst" ;;
    esac
}

ok_md5() {
    _m="$(md5sum "$1" 2>/dev/null | awk '{print $1}')"
    if [ -z "$_m" ]; then
        ok_die "$OK_STEP" "$1" "能算出 md5" "md5sum 无输出" "确认 md5sum 可用且文件可读" "$OK_EXIT_VERIFY"
    fi
    printf '%s' "$_m"
}

ok_perm_set() {
    _p="$1"; _m="$2"
    if ! chmod "$_m" "$_p" 2>/dev/null; then
        if [ "$OK_SIM" = "1" ]; then
            ok_warn "SIM: chmod 在 Windows 上无 POSIX 语义（$_p），已记录到 .sim/perm"
        else
            ok_die chmod "$_p" "chmod $_m 成功" "chmod 失败" "目标只读或不属于当前用户；检查挂载选项" "$OK_EXIT_VERIFY"
        fi
    fi
    if [ "$OK_SIM" = "1" ]; then
        ok_perm_record "$_p" "$_m"
    fi
}

ok_perm_sim_file() {
    printf '%s/perm.%s' "$OK_SIM_DIR" "$(printf '%s' "$1" | tr '/' '_')"
}

ok_perm_record() {
    _p="$1"; _m="$2"
    ok_mkdir_p "$OK_SIM_DIR"
    if ! printf '%s\n' "$_m" > "$(ok_perm_sim_file "$_p")" 2>/dev/null; then
        ok_die "$OK_STEP" "$_p" "SIM 权限记录可写" "写 $(ok_perm_sim_file "$_p") 失败" "检查 SIM 根目录权限" "$OK_EXIT_VERIFY"
    fi
}

ok_perm_get() {
    _p="$1"
    if [ "$OK_SIM" = "1" ]; then
        _f="$(ok_perm_sim_file "$_p")"
        if [ -f "$_f" ]; then
            ok_trim "$(cat "$_f")"
            return 0
        fi
        return 1
    fi
    if ok_has stat; then
        _v="$(stat -c '%a' "$_p" 2>/dev/null)"
        if [ -n "$_v" ]; then
            ok_trim "$_v"
            return 0
        fi
    fi
    # 回退：解析 ls -ld 的 rwx 段（chmod 回读的兜底，不允许"读不到就当通过"）
    _l="$(ls -ld "$_p" 2>/dev/null | awk '{print $1}')"
    case "$_l" in
        ?rwxrwxrwx*) printf '777' ;;
        ?rwxr-xr-x*) printf '755' ;;
        ?rwxr-x---*) printf '750' ;;
        ?rw-r--r--*) printf '644' ;;
        ?rw-------*) printf '600' ;;
        *) return 1 ;;
    esac
    return 0
}

# ok_perm_check <path> <expect> <base> <dst>
ok_perm_check() {
    _p="$1"; _exp="$2"; _base="$3"; _dst="$4"
    _got="$(ok_perm_get "$_p")" || ok_die "$OK_STEP" "$_p" "权限可回读" "stat/ls 都读不到" "检查文件是否存在" "$OK_EXIT_VERIFY"
    _g="${_got:-0}"
    _e="$(printf '%s' "$_exp" | sed 's/^0*//')"
    _g2="$(printf '%s' "$_g" | sed 's/^0*//')"
    if [ "$_e" != "$_g2" ]; then
        ok_die "$OK_STEP" "$_dst" "权限 $_exp" "实际 $_got" "u 盘/adb push 丢可执行位；重新 chmod 或检查文件系统" "$OK_EXIT_VERIFY"
    fi
}

ok_sim_init() {
    OK_SIM_DIR="$OK_ROOT/.sim"
    ok_mkdir_p "$OK_SIM_DIR"
}

ok_link_atomic() {
    _target="$1"; _link="$2"
    if [ "$OK_DRY_RUN" = "1" ]; then
        ok_log INFO "DRY-RUN: 会把 $_link 指向 $_target"
        return 0
    fi
    if [ "$OK_SIM" = "1" ]; then
        # Windows 没有 POSIX symlink：用"指针文件 + 目录副本"模拟，使 current/... 路径在仿真里也真实可用
        ok_sim_init
        if ! printf '%s\n' "$_target" > "$OK_SIM_DIR/current" 2>/dev/null; then
            ok_die switch "$_link" "SIM current 指针可写" "写 .sim/current 失败" "检查 SIM 根目录" "$OK_EXIT_SWITCH"
        fi
        if [ "$OK_DRY_RUN" = "1" ]; then return 0; fi
        rm -rf "$_link"
        ok_mkdir_p "$_link"
        if ! cp -R "$_target/." "$_link/"; then
            ok_die switch "$_link" "SIM current 副本可创建" "cp -R 失败" "检查 SIM 根目录空间/权限" "$OK_EXIT_SWITCH"
        fi
        return 0
    fi
    if [ -d "$_link" ] && [ ! -L "$_link" ]; then
        _stash="${_link}.dircopy.$$"
        ok_warn "current 是真实目录（异常残留），先移开 -> $_stash"
        if ! mv "$_link" "$_stash"; then
            ok_die switch "$_link" "可移开真实目录" "mv 失败" "检查 /blackbox 权限" "$OK_EXIT_SWITCH"
        fi
    fi
    _tmp="${_link}.new.$$"
    rm -f "$_tmp"
    # ★★ 2026-12-01 真机事故（toybox mv 跟随符号链接）：
    #   原来这里是 `ln -s target .tmp && mv -f .tmp current`。toybox/busybox 的 mv
    #   在**目标是符号链接**时会跟随它，把 .tmp 移动进链接指向的目录里 —— 返回 0，
    #   看上去成功，但 current 永远指向旧版本；安装器据此判失败（exit 6）。
    #   实测现场：current -> versions/1 没变，而 versions/1/.tmp -> versions/2 出现了，
    #   也就是新链接被"搬进"了旧版本目录。
    #   ln -sfn 是"先 unlink 再 symlink"，不跟随，才是这里要的语义（tools/okbox.sh
    #   一直这么写）。原子性用不着 rename：单条 symlink 的 unlink+symlink 窗口里
    #   就算被打断，下一次安装重跑即可，而"切不过去"是必现故障。
    if [ -e "$_link" ] && [ ! -L "$_link" ]; then
        ok_die switch "$_link" "是符号链接（或不存在）" "已存在且不是符号链接" \
            "先人工确认并移走该路径，再重跑安装" "$OK_EXIT_SWITCH"
    fi
    if ! ln -sfn "$_target" "$_link"; then
        ok_die switch "$_link" "可创建符号链接" "ln -sfn 失败（文件系统必须支持 symlink）" \
            "确认 /blackbox 是 ext4 且未以 ro 挂载" "$OK_EXIT_SWITCH"
    fi
    # 回读验收：不认 ln 的退出码，只认 readlink 出来的值（这是唯一真相）
    _now="$(ok_current_target)"
    if [ "$_now" != "$_target" ]; then
        ok_die switch "$_link" "$_link -> $_target" "$_link -> '$_now'" \
            "切换未生效；检查 symlink 是否被替换成目录" "$OK_EXIT_SWITCH"
    fi
}

# 把用户级命令链到 PATH 目录，让设备上能直接敲 okhelp / okamibox。
# 只建符号链接，不写 /usr 里的普通文件（RELIABILITY：根分区只允许 symlink）；
# 失败只 WARN，不影响安装 —— 有的系统 /usr/local/bin 只读或不存在。
# 2026-11-30：维护者提醒（BBUI install-cmds.sh 的 /usr/bin 短命令），补到部署器。
ok_link_commands() {
    # 把用户级命令链到 PATH 目录，让设备上能直接敲 okamibox / okhelp。
    #
    # ★ 2026-12-01 真机三次踩坑后的定稿（改之前先读这段）：
    #   1) 原来用 "$OK_ROOT/bin/$n"，而 OK_ROOT 是安装根 /blackbox/okamibox，
    #      二进制实际在 <root>/versions/<seq>/bin（经 <root>/current 暴露）——
    #      于是每一步都 "源不存在"，静默跳过，装完敲命令 not found。
    #   2) 根分区是 ext4 **ro** 挂载，/usr/local/bin 即使 777 也写不进去，
    #      直接 ln 报 "Read-only file system"；必须先 remount,rw。
    #   3) 这个函数在 `set -e` 下运行，任何一步非零退出码都会让整份安装以
    #      "步骤 switch 失败"收场（即使文件其实都装好了）。所以**每一行都必须
    #      容错**，并且函数最后无条件 return 0：链接失败只能是 WARN，绝不能
    #      把安装结果变成失败。
    _lnk_names="okamibox okhelp"
    if [ "$OK_DRY_RUN" = "1" ]; then
        ok_log INFO "DRY-RUN: 会把 $_lnk_names 链到 /usr/local/bin"
        return 0
    fi
    if [ "$OK_SIM" = "1" ]; then
        ok_log INFO "SIM: 跳过短命令链接（Windows 无 POSIX symlink）"
        return 0
    fi
    _lnk_ok=0
    _lnk_need=0
    for _n in $_lnk_names; do
        _lnk_need=$((_lnk_need + 1))
    done
    # 第一轮：直接建（rootfs 若恰好可写就一次成功，不必动挂载）
    _lnk_dir="/usr/local/bin"
    if [ -d "$_lnk_dir" ]; then
        for _n in $_lnk_names; do
            _src="$OK_GEN_CURRENT_LINK/bin/$_n"
            [ -f "$_src" ] || _src="$OK_ROOT/bin/$_n"
            if [ ! -f "$_src" ] && [ "$_n" = "okhelp" ] && [ -f /tmp/okhelp ]; then
                _src="/tmp/okhelp"
            fi
            [ -f "$_src" ] || continue
            if ln -sfn "$_src" "$_lnk_dir/$_n" 2>/dev/null; then
                _lnk_ok=$((_lnk_ok + 1))
            fi
        done
    else
        ok_warn "跳过短命令链接：$_lnk_dir 不存在"
    fi
    # 第二轮：还差就临时 remount rw 再建一次，建完立刻恢复 ro
    if [ "$_lnk_ok" -lt "$_lnk_need" ] && [ -d "$_lnk_dir" ]; then
        _lnk_rw=0
        if timeout 15 mount -o remount,rw / 2>/dev/null; then
            _lnk_rw=1
            ok_log INFO "根分区临时 remount rw（建短命令链接，随后恢复 ro）"
        fi
        if [ "$_lnk_rw" = "1" ]; then
            for _n in $_lnk_names; do
                _src="$OK_GEN_CURRENT_LINK/bin/$_n"
                [ -f "$_src" ] || _src="$OK_ROOT/bin/$_n"
                if [ ! -f "$_src" ] && [ "$_n" = "okhelp" ] && [ -f /tmp/okhelp ]; then
                    _src="/tmp/okhelp"
                fi
                if [ -f "$_src" ] && ln -sfn "$_src" "$_lnk_dir/$_n" 2>/dev/null; then
                    _lnk_ok=$((_lnk_ok + 1))
                fi
            done
            if ! sync 2>/dev/null; then
                ok_warn "sync 失败（写入可能未落盘；重启可能丢失，请手工 sync）"
            fi
            if ! timeout 15 mount -o remount,ro / 2>/dev/null; then
                ok_warn "根分区 remount ro 失败（仍可写；重启即恢复，但请检查）"
            fi
        else
            ok_warn "根分区不能 remount rw：短命令跳过后两轮，只能手工建"
        fi
    fi
    # 验收：真的能在 PATH 里解析到才算成功。这一步缺失时"安装报成功、
    # 用户敲命令没反应"会长期没人发现（只 WARN 的日志没人看）。
    for _n in $_lnk_names; do
        if command -v "$_n" >/dev/null 2>&1; then
            ok_log INFO "短命令可用：$_n -> $(command -v "$_n" 2>/dev/null)"
        else
            ok_warn "短命令不可用：$_n（不在 PATH 或链接未建成）"
        fi
    done
    return 0
}

ok_current_target() {
    if [ "$OK_SIM" = "1" ]; then
        [ -f "$OK_SIM_DIR/current" ] && ok_trim "$(cat "$OK_SIM_DIR/current")"
        return 0
    fi
    if ok_has readlink; then
        readlink "$OK_GEN_CURRENT_LINK" 2>/dev/null
        return 0
    fi
    ok_trim "$(ls -ld "$OK_GEN_CURRENT_LINK" 2>/dev/null | sed 's/.* -> //')"
}

ok_systemctl() {
    if [ "$OK_SIM" = "1" ]; then
        ok_sim_init
        printf 'systemctl %s\n' "$*" >> "$OK_SIM_DIR/systemctl.log"
        return 0
    fi
    if ! ok_has systemctl; then
        ok_warn "设备上没有 systemctl，跳过: systemctl $*"
        return 0
    fi
    systemctl "$@"
}

ok_service_active() {
    _unit="$1"
    if [ "$OK_SIM" = "1" ]; then
        return 1
    fi
    if ! ok_has systemctl; then
        return 1
    fi
    if systemctl is-active --quiet "$_unit" 2>/dev/null; then
        return 0
    fi
    return 1
}

ok_free_kb() {
    df -kP "$1" 2>/dev/null | awk 'NR==2 {print $4}' | tr -d '\r'
}

ok_file_size() {
    wc -c < "$1" 2>/dev/null | tr -d ' \r\n'
}

ok_run_timeout() {
    _t="$1"
    shift
    if ok_has timeout; then
        timeout "$_t" "$@"
    else
        "$@"
    fi
}

# 把落点表里基于默认根的绝对路径重写到 --root 指定的根（演练/换根时必须，
# 否则会去写真实的 /blackbox 而绕过 root 覆盖）。
ok_rebase() { printf '%s' "$1" | sed "s|^$OK_GEN_ROOT|$OK_ROOT|"; }

ok_rebase_paths() {
    if [ "${OK_REBASED:-0}" = "1" ]; then return 0; fi
    OK_REBASED=1
    if [ "$OK_ROOT" = "$OK_GEN_ROOT" ]; then return 0; fi
    ok_log INFO "重写落点表路径：$OK_GEN_ROOT -> $OK_ROOT"
    OK_GEN_VERSIONS_DIR="$(ok_rebase "$OK_GEN_VERSIONS_DIR")"
    OK_GEN_CURRENT_LINK="$(ok_rebase "$OK_GEN_CURRENT_LINK")"
    OK_GEN_INCOMING_ROOT="$(ok_rebase "$OK_GEN_INCOMING_ROOT")"
    OK_GEN_STATE_DIR="$(ok_rebase "$OK_GEN_STATE_DIR")"
    OK_GEN_SEQ_FILE="$(ok_rebase "$OK_GEN_SEQ_FILE")"
    OK_GEN_LAST_GOOD_SEQ_FILE="$(ok_rebase "$OK_GEN_LAST_GOOD_SEQ_FILE")"
    OK_GEN_VERSION_FILE="$(ok_rebase "$OK_GEN_VERSION_FILE")"
    OK_GEN_BACKUP_DIR="$(ok_rebase "$OK_GEN_BACKUP_DIR")"
    OK_GEN_LOG_DIR="$(ok_rebase "$OK_GEN_LOG_DIR")"
    OK_GEN_DEPLOY_LOG="$(ok_rebase "$OK_GEN_DEPLOY_LOG")"
    OK_GEN_RUN_DIR="$(ok_rebase "$OK_GEN_RUN_DIR")"
    OK_GEN_INSTALL_MANIFEST_ON_DEVICE="$(ok_rebase "$OK_GEN_INSTALL_MANIFEST_ON_DEVICE")"
    return 0
}

# UI 的 --self-check 需要真实 wayland 会话（platform.screen 要铺一层纯黑/亮屏）。
# install 在 adb shell 里跑，默认没有 XDG_RUNTIME_DIR/WAYLAND_DISPLAY；直接跑会把
# "没有会话"误判成"UI 不可用"（真机 2026-11-30 16:49 踩过：wl=0 导致 2 项失败）。
# 优先从 gui.service 的 Environment 读（随固件/显示面不同），读不到用清单兜底值。
ok_session_env() {
    _env=""
    if ok_has systemctl; then
        _raw="$(systemctl show gui -p Environment --no-pager 2>/dev/null | sed -n 's/^Environment=//p')"
        for _kv in $_raw; do
            case "$_kv" in
                XDG_RUNTIME_DIR=*) _env="$_env $_kv" ;;
                WAYLAND_DISPLAY=*) _env="$_env $_kv" ;;
            esac
        done
    fi
    if [ -z "${_env# }" ]; then
        _env="${OK_GEN_WAYLAND_ENV:-}"
    fi
    printf '%s' "$(printf '%s' "$_env" | sed 's/^ *//')"
}

ok_load_manifest_sh() {
    _g="$1"
    if [ ! -f "$_g" ]; then
        ok_die manifest "$_g" "落点表存在" "文件缺失" "PC 端重跑 deploy/gen/generate.ps1 并重新 push" "$OK_EXIT_MANIFEST"
    fi
    . "$_g"
    # 生成物内部用 set -eu 保证"残缺即中断"；这里恢复调用方的容错语义
    # （部署流程大量使用 "if ! cmd; then 降级" 的结构，不能被 -e 打断）
    set +e
    if [ -z "${OK_GEN_ROOT:-}" ]; then
        ok_die manifest "$_g" "OK_GEN_ROOT 非空" "空" "生成物损坏，PC 端重新生成" "$OK_EXIT_MANIFEST"
    fi
    if [ -z "${OK_GEN_FILES:-}" ]; then
        ok_die manifest "$_g" "OK_GEN_FILES 非空" "空" "生成物损坏，PC 端重新生成" "$OK_EXIT_MANIFEST"
    fi
}

# ok_for_each_file <callback> —— 遍历生成的文件表（当前 shell 内执行，回调里 exit 会退出脚本）
ok_for_each_file() {
    _cb="$1"
    while IFS='|' read -r _id _dst _base _mode _kind _mirror _required _overwrite _postact; do
        [ -n "$_id" ] || continue
        "$_cb" "$_id" "$_dst" "$_base" "$_mode" "$_kind" "$_mirror" "$_required" "$_overwrite" "$_postact"
    done <<OK_FILE_TABLE
$OK_GEN_FILES
OK_FILE_TABLE
}

ok_print_result_ok() {
    printf 'OK-RESULT status=ok seq=%s build_id=%s version=%s root=%s current=%s backup=%s files=%s\n' \
        "$1" "$2" "$3" "$OK_ROOT" "$4" "${5:-none}" "${6:-0}"
}

ok_print_result_fail() {
    printf 'OK-RESULT status=fail seq=%s step=%s reason=%s\n' "${1:-0}" "${2:-unknown}" "${3:-unknown}"
}
