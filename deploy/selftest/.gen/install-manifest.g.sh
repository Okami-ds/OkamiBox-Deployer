#!/bin/sh
# ============================================================================
# 自动生成，勿手改。
# 来源：deploy/manifest.json（唯一清单源）+ deploy/gen/generate.ps1
# 设备侧脚本（deploy-apply.sh / deploy-rollback.sh）source 本文件取落点表。
# ============================================================================
set -eu
OK_GEN_SCHEMA=1
OK_GEN_MANIFEST_SHA256='e8f9e82192e8fe11a4b5dc2230d85add4dae69f85f6f0945ba42ab084f4cf87a'
OK_GEN_MANIFEST_REVISION=1
OK_GEN_PRODUCT_ID='okamibox'
OK_GEN_PRODUCT_NAME='OkamiBox'
OK_GEN_CHANNEL='selftest'
OK_GEN_BUILD_ID_SOURCE='deploy/selftest/fixtures/build/BUILD_ID'
OK_GEN_PRIMARY_BINARY='deploy/selftest/fixtures/build/okamibox'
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
OK_GEN_MIRROR_SUBDIR='okamibox'
OK_GEN_MIRROR_CANDIDATES='/mnt/media_rw/sd/home'
OK_GEN_DEVICE_MODELS='AC204'
OK_GEN_MIN_FREE_BYTES=4194304
OK_GEN_WAYLAND_ENV=''
OK_GEN_SVC_MAIN_UNIT='okamibox.service'
OK_GEN_SVC_MAIN_OPTIONAL=0
OK_GEN_SVC_MAIN_STOP=1
OK_GEN_SVC_MAIN_START=1
OK_GEN_SVC_MAIN_PROBE='systemctl is-active --quiet okamibox.service'
OK_GEN_SVC_MAIN_PROBE_TIMEOUT=10
OK_GEN_SELFCHECK_ARGV='--self-check'
OK_GEN_SELFCHECK_TIMEOUT=20
OK_GEN_SELFCHECK_CRASH_WARN=0
OK_GEN_SELFCHECK_CRASH_SIGNALS=''
OK_GEN_SELFCHECK_CRASH_REQUIRES=''
OK_GEN_CRON_ALLOWED=0
# 文件表（顺序即安装顺序）：id|dst|base|mode|kind|mirror|required|overwrite|postActions
OK_GEN_FILES='
bin.okamibox|bin/okamibox|root|0755|sh|0|1|1|
svc.unit.main|/etc/systemd/system/okamibox.service|abs|0644|systemd|1|1|1|systemd-daemon-reload,systemd-enable:okamibox.service
cfg.default|/etc/okamibox/okamibox.conf|abs|0644|config|1|0|0|
dev.lib|deploy/lib.sh|root|0644|sh|0|1|1|
dev.apply|deploy/deploy-apply.sh|root|0755|sh|1|1|1|
dev.rollback|deploy/deploy-rollback.sh|root|0755|sh|1|1|1|
dev.uninstall|deploy/deploy-uninstall.sh|root|0755|sh|1|1|1|
dev.manifest|deploy/install-manifest.sh|root|0644|sh|1|1|1|
'
# 自检：生成物残缺时立即中断（BRIEF §6.2 静默失败分解）
if [ -z "${OK_GEN_SCHEMA:-}" ] || [ "$OK_GEN_SCHEMA" != "1" ] || [ -z "${OK_GEN_ROOT:-}" ] || [ -z "${OK_GEN_FILES:-}" ]; then
    echo "install-manifest: 生成物损坏（schema/root/files 缺失），拒绝继续" >&2
    exit 3
fi
