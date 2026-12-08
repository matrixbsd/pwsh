# Simples script para instalação de MSI via rede.

#Requires -Version 5.1

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string[]]$ComputerName,

    [Parameter(Mandatory = $true)]
    [string]$MsiPath,

    [Parameter(Mandatory = $false)]
    [PSCredential]$Credential,

    [string]$LogDirectory = "$PSScriptRoot\Logs",

    [string]$AdditionalArguments = "",

    [switch]$ForceInstall
)

$ErrorActionPreference = "Stop"

# ==========================================
# CONFIGURACOES INICIAIS
# ==========================================

$Timestamp = Get-Date -Format "yyyyMMdd_HHmmss"

New-Item -Path $LogDirectory `
    -ItemType Directory -Force | Out-Null

$ExecutionLog = Join-Path $LogDirectory `
    "Deploy_$Timestamp.log"

$ReportPath = Join-Path $LogDirectory `
    "Deploy_$Timestamp.csv"

$Results = @()

function Write-Log {
    param(
        [string]$Message,

        [ValidateSet("INFO", "OK", "WARN", "ERROR")]
        [string]$Level = "INFO"
    )

    $Line = "[{0}] [{1}] {2}" -f `
        (Get-Date -Format "yyyy-MM-dd HH:mm:ss"),
        $Level,
        $Message

    $Color = switch ($Level) {
        "INFO"  { "Cyan" }
        "OK"    { "Green" }
        "WARN"  { "Yellow" }
        "ERROR" { "Red" }
    }

    Write-Host $Line -ForegroundColor $Color

    Add-Content -Path $ExecutionLog `
        -Value $Line -Encoding UTF8
}

# ==========================================
# VALIDAR PACOTE MSI
# ==========================================

if (-not (Test-Path -LiteralPath $MsiPath -PathType Leaf)) {
    throw "Pacote MSI nao encontrado: $MsiPath"
}

$MsiPath = (Get-Item -LiteralPath $MsiPath).FullName

if ([IO.Path]::GetExtension($MsiPath) -ne ".msi") {
    throw "O arquivo informado precisa ser um MSI."
}

$MsiName = Split-Path $MsiPath -Leaf

$LocalHash = (Get-FileHash `
    -LiteralPath $MsiPath `
    -Algorithm SHA256).Hash

# ==========================================
# OBTER METADADOS DO MSI
# ==========================================

function Get-MsiProperty {
    param(
        [string]$Path,
        [string]$Property
    )

    $Installer = $null
    $Database = $null
    $View = $null
    $Record = $null

    try {
        $Installer = New-Object `
            -ComObject WindowsInstaller.Installer

        $Database = $Installer.GetType().InvokeMember(
            "OpenDatabase",
            "InvokeMethod",
            $null,
            $Installer,
            @($Path, 0)
        )

        $Query = "SELECT ``Value`` FROM ``Property`` " +
                 "WHERE ``Property`` = '$Property'"

        $View = $Database.GetType().InvokeMember(
            "OpenView",
            "InvokeMethod",
            $null,
            $Database,
            @($Query)
        )

        $View.GetType().InvokeMember(
            "Execute",
            "InvokeMethod",
            $null,
            $View,
            $null
        ) | Out-Null

        $Record = $View.GetType().InvokeMember(
            "Fetch",
            "InvokeMethod",
            $null,
            $View,
            $null
        )

        if ($Record) {
            return $Record.GetType().InvokeMember(
                "StringData",
                "GetProperty",
                $null,
                $Record,
                1
            )
        }
    }
    finally {
        foreach ($Object in @(
            $Record, $View, $Database, $Installer
        )) {
            if ($null -ne $Object) {
                [void][Runtime.InteropServices.Marshal]::
                    ReleaseComObject($Object)
            }
        }
    }
}

$ProductCode = Get-MsiProperty `
    -Path $MsiPath -Property "ProductCode"

$ProductName = Get-MsiProperty `
    -Path $MsiPath -Property "ProductName"

$ProductVersion = Get-MsiProperty `
    -Path $MsiPath -Property "ProductVersion"

if (-not $ProductCode -or -not $ProductVersion) {
    throw "Nao foi possivel identificar o produto MSI."
}

Write-Log "Pacote: $MsiPath"
Write-Log "Produto: $ProductName"
Write-Log "Versao: $ProductVersion"
Write-Log "ProductCode: $ProductCode"
Write-Log "SHA256: $LocalHash"

# ==========================================
# TESTAR WINRM
# ==========================================

function Test-RemoteWinRM {
    param([string]$Target)

    try {
        $Params = @{
            ComputerName = $Target
            ErrorAction  = "Stop"
        }

        if ($Credential) {
            $Params.Credential = $Credential
            $Params.Authentication = "Negotiate"
        }

        Test-WSMan @Params | Out-Null

        return $true
    }
    catch {
        return $false
    }
}

# ==========================================
# ATIVAR WINRM VIA WMI / DCOM
# ==========================================

function Enable-RemoteWinRM {
    param([string]$Target)

    $CimSession = $null

    try {
        Write-Log "${Target}: Tentando ativar WinRM via DCOM." "WARN"

        $SessionOption = New-CimSessionOption `
            -Protocol Dcom

        $Params = @{
            ComputerName  = $Target
            SessionOption = $SessionOption
            ErrorAction   = "Stop"
        }

        if ($Credential) {
            $Params.Credential = $Credential
        }

        $CimSession = New-CimSession @Params

        $Command = 'powershell.exe -NoProfile -NonInteractive ' +
                   '-Command "Enable-PSRemoting -Force"'

        $Process = Invoke-CimMethod `
            -CimSession $CimSession `
            -ClassName Win32_Process `
            -MethodName Create `
            -Arguments @{
                CommandLine = $Command
            }

        if ($Process.ReturnValue -ne 0) {
            throw "Falha WMI. Codigo: $($Process.ReturnValue)"
        }

        Write-Log "${Target}: Aguardando ativacao do WinRM."

        for ($Attempt = 1; $Attempt -le 6; $Attempt++) {

            Start-Sleep -Seconds 5

            if (Test-RemoteWinRM -Target $Target) {
                Write-Log "${Target}: WinRM disponivel." "OK"
                return $true
            }
        }

        throw "WinRM nao respondeu apos as tentativas."
    }
    catch {
        Write-Log "${Target}: $($_.Exception.Message)" "ERROR"
        return $false
    }
    finally {
        if ($CimSession) {
            Remove-CimSession -CimSession $CimSession `
                -ErrorAction SilentlyContinue
        }
    }
}

# ==========================================
# VALIDAR PRODUTO NO REGISTRO REMOTO
# ==========================================

$CheckInstalled = {
    param($Code)

    $Paths = @(
        "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\$Code",
        "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\$Code"
    )

    foreach ($Path in $Paths) {
        if (Test-Path -LiteralPath $Path) {

            $App = Get-ItemProperty -LiteralPath $Path

            return [PSCustomObject]@{
                Installed      = $true
                DisplayName    = $App.DisplayName
                DisplayVersion = $App.DisplayVersion
                ProductCode    = $Code
            }
        }
    }

    return [PSCustomObject]@{
        Installed      = $false
        DisplayName    = $null
        DisplayVersion = $null
        ProductCode    = $Code
    }
}

# ==========================================
# PROCESSAR COMPUTADORES
# ==========================================

$Targets = $ComputerName |
    ForEach-Object { $_.Trim() } |
    Where-Object { $_ } |
    Sort-Object -Unique

foreach ($Target in $Targets) {

    $Session = $null
    $RemoteDirectory = $null
    $RemoteLog = $null

    $StartTime = Get-Date

    $Result = [ordered]@{
        ComputerName      = $Target
        WinRM             = "Unknown"
        Session           = "NotCreated"
        ProductName       = $ProductName
        ProductCode       = $ProductCode
        ExpectedVersion   = $ProductVersion
        InstalledVersion  = ""
        ExitCode          = ""
        RebootRequired    = $false
        Status            = "Pending"
        Error             = ""
        InstallationLog   = ""
        DurationSeconds   = 0
        Date              = $StartTime
    }

    Write-Host ""
    Write-Log "=========================================="
    Write-Log "Processando: $Target"
    Write-Log "=========================================="

    try {

        # 1. Verificar WinRM

        if (Test-RemoteWinRM -Target $Target) {
            $Result.WinRM = "Active"
            Write-Log "${Target}: WinRM ativo." "OK"
        }
        else {
            $Result.WinRM = "Unavailable"

            if (-not (Enable-RemoteWinRM -Target $Target)) {
                throw "Nao foi possivel ativar o WinRM."
            }

            $Result.WinRM = "EnabledRemotely"
        }

        # 2. Criar PSSession

        $SessionParams = @{
            ComputerName   = $Target
            Authentication = "Negotiate"
            ErrorAction    = "Stop"
            SessionOption  = (
                New-PSSessionOption -OpenTimeout 30000
            )
        }

        if ($Credential) {
            $SessionParams.Credential = $Credential
        }

        $Session = New-PSSession @SessionParams

        $Result.Session = "Connected"

        Write-Log "${Target}: PSSession estabelecida." "OK"

        # 3. Verificar instalacao existente

        $Before = Invoke-Command `
            -Session $Session `
            -ScriptBlock $CheckInstalled `
            -ArgumentList $ProductCode

        $Result.InstalledVersion = $Before.DisplayVersion

        if (
            $Before.Installed -and
            $Before.DisplayVersion -eq $ProductVersion -and
            -not $ForceInstall
        ) {
            $Result.Status = "AlreadyInstalled"

            Write-Log "${Target}: Versao ja instalada." "OK"

            continue
        }

        # 4. Criar diretorio temporario remoto

        $RemoteDirectory = Invoke-Command `
            -Session $Session `
            -ScriptBlock {

                $Directory = Join-Path `
                    "$env:windir\Temp" `
                    ("MSIDeploy_" + [guid]::NewGuid().ToString())

                New-Item -Path $Directory `
                    -ItemType Directory -Force | Out-Null

                return $Directory
            }

        $RemoteMsi = "$RemoteDirectory\$MsiName"
        $RemoteLog = "$RemoteDirectory\installation.log"

        # 5. Transferir MSI

        Write-Log "${Target}: Transferindo pacote MSI."

        Copy-Item `
            -LiteralPath $MsiPath `
            -Destination $RemoteMsi `
            -ToSession $Session `
            -Force

        # 6. Validar integridade do arquivo

        $RemoteHash = Invoke-Command `
            -Session $Session `
            -ScriptBlock {
                param($Path)

                (Get-FileHash `
                    -LiteralPath $Path `
                    -Algorithm SHA256).Hash

            } -ArgumentList $RemoteMsi

        if ($RemoteHash -ne $LocalHash) {
            throw "Hash SHA256 divergente."
        }

        Write-Log "${Target}: Integridade validada." "OK"

        # 7. Executar instalacao

        Write-Log "${Target}: Iniciando instalacao."

        $Installation = Invoke-Command `
            -Session $Session `
            -ScriptBlock {

                param($Msi, $Log, $Extra)

                $Arguments = "/i `"$Msi`" /qn /norestart " +
                             "REBOOT=ReallySuppress " +
                             "/L*v `"$Log`" $Extra"

                $Process = Start-Process `
                    -FilePath "$env:windir\System32\msiexec.exe" `
                    -ArgumentList $Arguments `
                    -Wait `
                    -PassThru

                [PSCustomObject]@{
                    ExitCode = $Process.ExitCode
                }

            } -ArgumentList @(
                $RemoteMsi,
                $RemoteLog,
                $AdditionalArguments
            )

        $ExitCode = [int]$Installation.ExitCode

        $Result.ExitCode = $ExitCode

        switch ($ExitCode) {

            0 {
                Write-Log "${Target}: MSI executado com sucesso." "OK"
            }

            3010 {
                $Result.RebootRequired = $true
                Write-Log "${Target}: Reinicializacao necessaria." "WARN"
            }

            1641 {
                $Result.RebootRequired = $true
                Write-Log "${Target}: MSI iniciou reinicializacao." "WARN"
            }

            default {
                throw "Falha na instalacao. Codigo MSI: $ExitCode"
            }
        }

        # 8. Validar instalacao

        Write-Log "${Target}: Validando produto instalado."

        $After = Invoke-Command `
            -Session $Session `
            -ScriptBlock $CheckInstalled `
            -ArgumentList $ProductCode

        $Result.InstalledVersion = $After.DisplayVersion

        if (
            $After.Installed -and
            $After.DisplayVersion -eq $ProductVersion
        ) {

            if ($Result.RebootRequired) {
                $Result.Status = "SuccessRebootRequired"
            }
            else {
                $Result.Status = "Success"
            }

            Write-Log "${Target}: Instalacao validada." "OK"
        }
        else {
            $Result.Status = "ValidationFailed"

            throw "Produto ou versao esperada nao encontrado."
        }
    }
    catch {

        if ($Result.Status -ne "ValidationFailed") {
            $Result.Status = "Failed"
        }

        $Result.Error = $_.Exception.Message

        Write-Log "${Target}: $($_.Exception.Message)" "ERROR"
    }
    finally {

        # 9. Recuperar log do MSI

        $LogRecovered = $false

        if ($Session -and $Session.State -eq "Opened") {

            if ($RemoteLog) {

                try {
                    $LogExists = Invoke-Command `
                        -Session $Session `
                        -ScriptBlock {
                            param($Path)
                            Test-Path -LiteralPath $Path
                        } -ArgumentList $RemoteLog

                    if ($LogExists) {

                        $SafeTarget = $Target -replace '[^\w.-]', '_'

                        $LocalMsiLog = Join-Path $LogDirectory `
                            "${SafeTarget}_${Timestamp}_MSI.log"

                        Copy-Item `
                            -FromSession $Session `
                            -LiteralPath $RemoteLog `
                            -Destination $LocalMsiLog `
                            -Force

                        $Result.InstallationLog = $LocalMsiLog
                    }

                    $LogRecovered = $true
                }
                catch {
                    Write-Log "${Target}: Falha ao recuperar log MSI." "WARN"
                }
            }

            # 10. Limpar diretorio temporario

            if ($RemoteDirectory) {

                if ($LogRecovered -or -not $RemoteLog) {

                    try {
                        Invoke-Command `
                            -Session $Session `
                            -ScriptBlock {
                                param($Path)

                                Remove-Item `
                                    -LiteralPath $Path `
                                    -Recurse -Force `
                                    -ErrorAction Stop

                            } -ArgumentList $RemoteDirectory
                    }
                    catch {
                        Write-Log "${Target}: Falha na limpeza remota." "WARN"
                    }
                }
                else {
                    Write-Log "${Target}: Log preservado em $RemoteDirectory" "WARN"
                }
            }
        }

        # 11. Encerrar PSSession

        if ($Session) {

            Remove-PSSession `
                -Session $Session `
                -ErrorAction SilentlyContinue

            Write-Log "${Target}: Sessao encerrada."
        }

        $Result.DurationSeconds = [math]::Round(
            ((Get-Date) - $StartTime).TotalSeconds, 2
        )

        $Results += [PSCustomObject]$Result

        # Atualiza o CSV a cada computador

        $Results | Export-Csv `
            -Path $ReportPath `
            -NoTypeInformation `
            -Delimiter ";" `
            -Encoding UTF8
    }
}

# ==========================================
# RELATORIO FINAL
# ==========================================

Write-Host ""
Write-Log "========== RELATORIO FINAL =========="

$Results | Format-Table `
    ComputerName,
    WinRM,
    InstalledVersion,
    ExitCode,
    RebootRequired,
    Status,
    DurationSeconds -AutoSize

Write-Host ""

$Results |
    Group-Object Status |
    Select-Object Name, Count |
    Format-Table -AutoSize

Write-Log "Relatorio CSV: $ReportPath" "OK"
Write-Log "Log de execucao: $ExecutionLog" "OK"
