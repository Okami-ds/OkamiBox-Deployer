# ============================================================================
# 自动生成，勿手改。
# 来源：deploy/manifest.json（唯一清单源）+ deploy/gen/generate.ps1
# 改文件列表/目标路径/权限：只改 manifest.json，然后重新生成：
#     powershell -NoProfile -ExecutionPolicy Bypass -File deploy\gen\generate.ps1
# ============================================================================
# manifest-sha256: 6042b3015e55b8804d9899783b2b86f321b1b6733f209e57b0729e14b848ccf4
# manifest-revision: 5
$OkGenerated = @{
    Schema = 1
    ManifestSha256 = '6042b3015e55b8804d9899783b2b86f321b1b6733f209e57b0729e14b848ccf4'
    ManifestRevision = 5
    GeneratedBy = 'deploy/gen/generate.ps1'
    Product = @{
        Id = 'okamibox'
        Name = 'OKBOX'
        DisplayName = '神舆'
        Author = '阿神Okami'
        Channel = 'dev'
        ProductVersion = '0.1.0'
    }
    Build = @{
        Target = 'aarch64-linux-gnu.2.35'
        BuildIdSource = 'build/BUILD_ID'
        ArtifactDir = 'build'
        PrimaryBinary = 'build/okamibox'
    }
    Device = @{
        Models = @('AC204')
        ModelProps = @('ro.product.model', 'ro.product.device', 'ro.product.name')
        Abi = 'aarch64'
        MinFreeBytes = 16777216
        RequiredTools = @('sh', 'md5sum', 'stat', 'chmod', 'ln', 'readlink', 'df')
        OptionalTools = @('systemctl', 'getprop', 'sha256sum')
    }
    Paths = @{
        Root = '/blackbox/okamibox'
        VersionsDir = '/blackbox/okamibox/versions'
        CurrentLink = '/blackbox/okamibox/current'
        IncomingRoot = '/blackbox/okamibox/upgrade'
        StateDir = '/blackbox/okamibox/state'
        SeqFile = '/blackbox/okamibox/state/seq'
        LastGoodSeqFile = '/blackbox/okamibox/state/last_good_seq'
        VersionFile = '/blackbox/okamibox/VERSION'
        BackupDir = '/blackbox/okamibox/backup'
        LogDir = '/blackbox/okamibox/log'
        DeployLog = '/blackbox/okamibox/log/deploy.log'
        RunDir = '/blackbox/okamibox/run'
        InstallManifestOnDevice = '/blackbox/okamibox/deploy/install-manifest.sh'
        MirrorPolicy = '只写内部存储（emulated）；内存卡 /mnt/media_rw/sd 永不写入 —— 2026-12-05 用户的内存在卡曾被误格式化过，视频丢失，这条是硬规则（见 docs/39）'
        MirrorCandidates = @('/mnt/media_rw/emulated/home')
        MirrorSubdir = 'okamibox'
    }
    Services = @{
        Main = @{
            Unit = 'okamibox.service'
            Optional = $false
            StopBeforeSwitch = $true
            StartAfterSwitch = $true
            ProbeArgv = @('systemctl', 'is-active', '--quiet', 'okamibox.service')
            ProbeTimeoutSec = 10
        }
        Watchdog = @{
            Unit = 'okamibox-watchdog.service'
            Optional = $true
            StopBeforeSwitch = $false
            StartAfterSwitch = $true
            ProbeArgv = @()
            ProbeTimeoutSec = 10
        }
    }
    SelfCheck = @{
        Argv = @('--self-check')
        FallbackArgv = @(@('--version'), @('--print-paths'))
        TimeoutSec = 20
    }
    Idempotency = @{
        CronAllowed = $false
        BackupNaming = '<prevSeq>'
    }
    Files = @(
        @{
            Id = 'bin.okamibox'
            Src = 'build/okamibox'
            Dst = 'bin/okamibox'
            Base = 'root'
            Mode = '0755'
            Kind = 'elf'
            Mirror = $false
            Required = $true
            Overwrite = $true
            PostActions = @()
            AssertContains = @()
            AssertNotContains = @()
            Owner = 'platform+appscreen'
        }
        @{
            Id = 'bin.watchdog'
            Src = 'build/okamibox-watchdog'
            Dst = 'bin/okamibox-watchdog'
            Base = 'root'
            Mode = '0755'
            Kind = 'elf'
            Mirror = $false
            Required = $false
            Overwrite = $true
            PostActions = @()
            AssertContains = @()
            AssertNotContains = @()
            Owner = 'platform'
        }
        @{
            Id = 'bin.okamid'
            Src = 'build/okamid'
            Dst = 'bin/okamid'
            Base = 'root'
            Mode = '0755'
            Kind = 'elf'
            Mirror = $false
            Required = $true
            Overwrite = $true
            PostActions = @()
            AssertContains = @()
            AssertNotContains = @()
            Owner = 'svcdeploy'
        }
        @{
            Id = 'bin.okhelp'
            Src = 'build/okhelp'
            Dst = 'bin/okhelp'
            Base = 'root'
            Mode = '0755'
            Kind = 'elf'
            Mirror = $false
            Required = $true
            Overwrite = $true
            PostActions = @()
            AssertContains = @()
            AssertNotContains = @()
            Owner = 'platform'
        }
        @{
            Id = 'svc.unit.main'
            Src = 'deploy/units/okamibox.service'
            Dst = '/etc/systemd/system/okamibox.service'
            Base = 'abs'
            Mode = '0644'
            Kind = 'systemd'
            Mirror = $true
            Required = $true
            Overwrite = $true
            PostActions = @('systemd-daemon-reload', 'systemd-enable:okamibox.service')
            AssertContains = @('Type=simple', 'Restart=on-failure', 'KillMode=process')
            AssertNotContains = @('MemoryMax')
            Owner = 'svcdeploy'
        }
        @{
            Id = 'svc.unit.watchdog'
            Src = 'deploy/units/okamibox-watchdog.service'
            Dst = '/etc/systemd/system/okamibox-watchdog.service'
            Base = 'abs'
            Mode = '0644'
            Kind = 'systemd'
            Mirror = $true
            Required = $false
            Overwrite = $true
            PostActions = @('systemd-daemon-reload', 'systemd-enable:okamibox-watchdog.service')
            AssertContains = @()
            AssertNotContains = @()
            Owner = 'svcdeploy'
        }
        @{
            Id = 'svc.unit.okamid'
            Src = 'svc/systemd/okamid.service'
            Dst = '/etc/systemd/system/okamid.service'
            Base = 'abs'
            Mode = '0644'
            Kind = 'systemd'
            Mirror = $true
            Required = $true
            Overwrite = $true
            PostActions = @('systemd-daemon-reload', 'systemd-enable:okamid.service')
            AssertContains = @('KillMode=process')
            AssertNotContains = @('MemoryMax')
            Owner = 'svcdeploy'
        }
        @{
            Id = 'cfg.default'
            Src = 'deploy/config/okamibox.conf.default'
            Dst = '/etc/okamibox/okamibox.conf'
            Base = 'abs'
            Mode = '0644'
            Kind = 'config'
            Mirror = $true
            Required = $true
            Overwrite = $false
            PostActions = @()
            AssertContains = @()
            AssertNotContains = @()
            Owner = 'architect+svcdeploy'
        }
        @{
            Id = 'dev.lib'
            Src = 'deploy/device/lib.sh'
            Dst = 'deploy/lib.sh'
            Base = 'root'
            Mode = '0644'
            Kind = 'sh'
            Mirror = $false
            Required = $true
            Overwrite = $true
            PostActions = @()
            AssertContains = @()
            AssertNotContains = @()
            Owner = 'svcdeploy'
        }
        @{
            Id = 'dev.apply'
            Src = 'deploy/device/deploy-apply.sh'
            Dst = 'deploy/deploy-apply.sh'
            Base = 'root'
            Mode = '0755'
            Kind = 'sh'
            Mirror = $true
            Required = $true
            Overwrite = $true
            PostActions = @()
            AssertContains = @()
            AssertNotContains = @()
            Owner = 'svcdeploy'
        }
        @{
            Id = 'dev.rollback'
            Src = 'deploy/device/deploy-rollback.sh'
            Dst = 'deploy/deploy-rollback.sh'
            Base = 'root'
            Mode = '0755'
            Kind = 'sh'
            Mirror = $true
            Required = $true
            Overwrite = $true
            PostActions = @()
            AssertContains = @()
            AssertNotContains = @()
            Owner = 'svcdeploy'
        }
        @{
            Id = 'dev.uninstall'
            Src = 'deploy/device/deploy-uninstall.sh'
            Dst = 'deploy/deploy-uninstall.sh'
            Base = 'root'
            Mode = '0755'
            Kind = 'sh'
            Mirror = $true
            Required = $true
            Overwrite = $true
            PostActions = @()
            AssertContains = @()
            AssertNotContains = @()
            Owner = 'svcdeploy'
        }
        @{
            Id = 'dev.manifest'
            Src = 'deploy/gen/generated/install-manifest.g.sh'
            Dst = 'deploy/install-manifest.sh'
            Base = 'root'
            Mode = '0644'
            Kind = 'sh'
            Mirror = $true
            Required = $true
            Overwrite = $true
            PostActions = @()
            AssertContains = @()
            AssertNotContains = @()
            Owner = 'svcdeploy'
        }
        @{
            Id = 'font.cjk'
            Src = 'deploy/fonts/Deng-Sub.ttf'
            Dst = 'fonts/Deng-Sub.ttf'
            Base = 'root'
            Mode = '0644'
            Kind = 'config'
            Mirror = $true
            Required = $true
            Overwrite = $true
            PostActions = @()
            AssertContains = @()
            AssertNotContains = @()
            Owner = 'uitoolkit'
        }
        @{
            Id = 'font.sg'
            Src = 'deploy/fonts/SG.ttf'
            Dst = 'fonts/SG.ttf'
            Base = 'root'
            Mode = '0644'
            Kind = 'config'
            Mirror = $true
            Required = $true
            Overwrite = $true
            PostActions = @()
            AssertContains = @()
            AssertNotContains = @()
            Owner = 'uitoolkit'
        }
        @{
            Id = 'font.cv'
            Src = 'deploy/fonts/CV.ttf'
            Dst = 'fonts/CV.ttf'
            Base = 'root'
            Mode = '0644'
            Kind = 'config'
            Mirror = $true
            Required = $true
            Overwrite = $true
            PostActions = @()
            AssertContains = @()
            AssertNotContains = @()
            Owner = 'uitoolkit'
        }
        @{
            Id = 'font.jbm'
            Src = 'deploy/fonts/JBM.ttf'
            Dst = 'fonts/JBM.ttf'
            Base = 'root'
            Mode = '0644'
            Kind = 'config'
            Mirror = $true
            Required = $true
            Overwrite = $true
            PostActions = @()
            AssertContains = @()
            AssertNotContains = @()
            Owner = 'uitoolkit'
        }
        @{
            Id = 'font.conf'
            Src = 'deploy/fonts/fonts.conf'
            Dst = 'fonts/fonts.conf'
            Base = 'root'
            Mode = '0644'
            Kind = 'config'
            Mirror = $true
            Required = $true
            Overwrite = $true
            PostActions = @()
            AssertContains = @()
            AssertNotContains = @()
            Owner = 'uitoolkit'
        }
    )
}
