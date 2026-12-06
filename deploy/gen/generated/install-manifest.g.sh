#!/bin/sh
# ============================================================================
# 自动生成，勿手改。
# 来源：deploy/manifest.json（唯一清单源）+ deploy/gen/generate.ps1
# 设备侧脚本（deploy-apply.sh / deploy-rollback.sh）source 本文件取落点表。
# ============================================================================
set -eu
OK_GEN_SCHEMA=1
OK_GEN_MANIFEST_SHA256='6042b3015e55b8804d9899783b2b86f321b1b6733f209e57b0729e14b848ccf4'
OK_GEN_MANIFEST_REVISION=5
OK_GEN_PRODUCT_ID='okamibox'
OK_GEN_PRODUCT_NAME='OKBOX'
OK_GEN_CHANNEL='dev'
OK_GEN_BUILD_ID_SOURCE='build/BUILD_ID'
OK_GEN_PRIMARY_BINARY='build/okamibox'
OK_GEN_ROOT='/blackbox/okamibox'
OK_GEN_VERSIONS_DIR='/blackbox/okamibox/versions'
OK_GEN_CURRENT_LINK='/blackbox/okamibox/current'
OK_GEN_INCOMING_ROOT='/blackbox/okamibox/upgrade'
OK_GEN_STATE_DIR='/blackbox/okamibox/state'
OK_GEN_SEQ_FILE='/blackbox/okamibox/state/seq'
OK_GEN_LAST_GOOD_SEQ_FILE='/blackbox/okamibox/state/last_good_seq'
OK_GEN_VERSION_FILE='/blackbox/okamibox/VERSION'
OK_GEN_BACKUP_DIR='/blackbox/okamibox/backup'
OK_GEN_LOG_DIR='/blackbox/okamibox/log'
OK_GEN_DEPLOY_LOG='/blackbox/okamibox/log/deploy.log'
OK_GEN_RUN_DIR='/blackbox/okamibox/run'
OK_GEN_INSTALL_MANIFEST_ON_DEVICE='/blackbox/okamibox/deploy/install-manifest.sh'
OK_GEN_MIRROR_POLICY='只写内部存储（emulated）；内存卡 /mnt/media_rw/sd 永不写入 —— 2026-12-05 用户的内存在卡曾被误格式化过，视频丢失，这条是硬规则（见 docs/39）'
OK_GEN_MIRROR_SUBDIR='okamibox'
OK_GEN_MIRROR_CANDIDATES='/mnt/media_rw/emulated/home'
OK_GEN_DEVICE_MODELS='AC204'
OK_GEN_MIN_FREE_BYTES=16777216
OK_GEN_WAYLAND_ENV='XDG_RUNTIME_DIR=/run/user/root WAYLAND_DISPLAY=wayland-1'
OK_GEN_SVC_MAIN_UNIT='okamibox.service'
OK_GEN_SVC_MAIN_OPTIONAL=0
OK_GEN_SVC_MAIN_STOP=1
OK_GEN_SVC_MAIN_START=1
OK_GEN_SVC_MAIN_PROBE='systemctl is-active --quiet okamibox.service'
OK_GEN_SVC_MAIN_PROBE_TIMEOUT=10
OK_GEN_SVC_WATCHDOG_UNIT='okamibox-watchdog.service'
OK_GEN_SVC_WATCHDOG_OPTIONAL=1
OK_GEN_SVC_WATCHDOG_STOP=0
OK_GEN_SVC_WATCHDOG_START=1
OK_GEN_SVC_WATCHDOG_PROBE=''
OK_GEN_SVC_WATCHDOG_PROBE_TIMEOUT=10
OK_GEN_SELFCHECK_ARGV='--self-check'
OK_GEN_SELFCHECK_TIMEOUT=20
OK_GEN_SELFCHECK_CRASH_WARN=1
OK_GEN_SELFCHECK_CRASH_SIGNALS='139 134 135'
OK_GEN_SELFCHECK_CRASH_REQUIRES='APPS_INIT'
OK_GEN_CRON_ALLOWED=0
# 文件表（顺序即安装顺序）：id|dst|base|mode|kind|mirror|required|overwrite|postActions
OK_GEN_FILES='
bin.okamibox|bin/okamibox|root|0755|elf|0|1|1|
bin.watchdog|bin/okamibox-watchdog|root|0755|elf|0|0|1|
bin.okamid|bin/okamid|root|0755|elf|0|1|1|
bin.okhelp|bin/okhelp|root|0755|elf|0|1|1|
svc.unit.main|/etc/systemd/system/okamibox.service|abs|0644|systemd|1|1|1|systemd-daemon-reload,systemd-enable:okamibox.service
svc.unit.watchdog|/etc/systemd/system/okamibox-watchdog.service|abs|0644|systemd|1|0|1|systemd-daemon-reload,systemd-enable:okamibox-watchdog.service
svc.unit.okamid|/etc/systemd/system/okamid.service|abs|0644|systemd|1|1|1|systemd-daemon-reload,systemd-enable:okamid.service
cfg.default|/etc/okamibox/okamibox.conf|abs|0644|config|1|1|0|
dev.lib|deploy/lib.sh|root|0644|sh|0|1|1|
dev.apply|deploy/deploy-apply.sh|root|0755|sh|1|1|1|
dev.rollback|deploy/deploy-rollback.sh|root|0755|sh|1|1|1|
dev.uninstall|deploy/deploy-uninstall.sh|root|0755|sh|1|1|1|
dev.manifest|deploy/install-manifest.sh|root|0644|sh|1|1|1|
font.cjk|fonts/Deng-Sub.ttf|root|0644|config|1|1|1|
font.sg|fonts/SG.ttf|root|0644|config|1|1|1|
font.cv|fonts/CV.ttf|root|0644|config|1|1|1|
font.jbm|fonts/JBM.ttf|root|0644|config|1|1|1|
font.conf|fonts/fonts.conf|root|0644|config|1|1|1|
'
# 自检：生成物残缺时立即中断（BRIEF §6.2 静默失败分解）
if [ -z "${OK_GEN_SCHEMA:-}" ] || [ "$OK_GEN_SCHEMA" != "1" ] || [ -z "${OK_GEN_ROOT:-}" ] || [ -z "${OK_GEN_FILES:-}" ]; then
    echo "install-manifest: 生成物损坏（schema/root/files 缺失），拒绝继续" >&2
    exit 3
fi
