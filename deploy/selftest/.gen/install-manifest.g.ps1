# ============================================================================
# 自动生成，勿手改。
# 来源：deploy/manifest.json（唯一清单源）+ deploy/gen/generate.ps1
# 改文件列表/目标路径/权限：只改 manifest.json，然后重新生成：
#     powershell -NoProfile -ExecutionPolicy Bypass -File deploy\gen\generate.ps1
# ============================================================================
# manifest-sha256: e8f9e82192e8fe11a4b5dc2230d85add4dae69f85f6f0945ba42ab084f4cf87a
# manifest-revision: 1
$OkGenerated = @{
    Schema = 1
    ManifestSha256 = 'e8f9e82192e8fe11a4b5dc2230d85add4dae69f85f6f0945ba42ab084f4cf87a'
    ManifestRevision = 1
    GeneratedBy = 'deploy/gen/generate.ps1'
    Product = @{
        Id = 'okamibox'
        Name = 'OkamiBox'
        DisplayName = '阿神盒'
        Author = '阿神Okami'
        Channel = 'selftest'
        ProductVersion = '0.1.0-selftest'
    }
    Build = @{
        Target = 'aarch64-linux-gnu.2.35'
        BuildIdSource = 'deploy/selftest/fixtures/build/BUILD_ID'
        ArtifactDir = 'deploy/selftest/fixtures/build'
        PrimaryBinary = 'deploy/selftest/fixtures/build/okamibox'
    }
    Device = @{
        Models = @('AC204')
        ModelProps = @('ro.product.model', 'ro.product.device')
        Abi = 'aarch64'
        MinFreeBytes = 4194304
        RequiredTools = @('sh', 'md5sum', 'stat', 'chmod', 'ln', 'readlink', 'df')
        OptionalTools = @('systemctl')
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
        MirrorCandidates = @('/mnt/media_rw/sd/home')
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
    }
    SelfCheck = @{
        Argv = @('--self-check')
        FallbackArgv = @(@('--version'))
        TimeoutSec = 20
    }
    Idempotency = @{
        CronAllowed = $false
        BackupNaming = '<prevSeq>'
    }
    Files = @(
        @{
            Id = 'bin.okamibox'
            Src = 'deploy/selftest/fixtures/build/okamibox'
            Dst = 'bin/okamibox'
            Base = 'root'
            Mode = '0755'
            Kind = 'sh'
            Mirror = $false
            Required = $true
            Overwrite = $true
            PostActions = @()
            AssertContains = @()
            AssertNotContains = @()
            Owner = 'selftest'
        }
        @{
            Id = 'svc.unit.main'
            Src = 'deploy/selftest/fixtures/okamibox.service'
            Dst = '/etc/systemd/system/okamibox.service'
            Base = 'abs'
            Mode = '0644'
            Kind = 'systemd'
            Mirror = $true
            Required = $true
            Overwrite = $true
            PostActions = @('systemd-daemon-reload', 'systemd-enable:okamibox.service')
            AssertContains = @()
            AssertNotContains = @()
            Owner = 'selftest'
        }
        @{
            Id = 'cfg.default'
            Src = 'deploy/selftest/fixtures/okamibox.conf.default'
            Dst = '/etc/okamibox/okamibox.conf'
            Base = 'abs'
            Mode = '0644'
            Kind = 'config'
            Mirror = $true
            Required = $false
            Overwrite = $false
            PostActions = @()
            AssertContains = @()
            AssertNotContains = @()
            Owner = 'selftest'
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
            Src = 'deploy/selftest/.gen/install-manifest.g.sh'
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
    )
}
