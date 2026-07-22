[CmdletBinding()]
param(
    [switch]$ValidateOnly,
    [switch]$SmokeTest,
    [switch]$DryRun,
    [switch]$NoElevation
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$script:AppName = 'WinSetupMate'
$script:AppVersion = '1.1.0'
$script:ScriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$script:CatalogPath = Join-Path $script:ScriptRoot 'packages.json'
$script:CancelRequested = $false
$script:InstallationRunning = $false
$script:InstallationFinished = $false
$script:CurrentProcess = $null
$script:LogFile = $null

function Test-IsAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-SystemArchitecture {
    $rawArchitecture = $env:PROCESSOR_ARCHITEW6432
    if ([string]::IsNullOrWhiteSpace($rawArchitecture)) {
        $rawArchitecture = $env:PROCESSOR_ARCHITECTURE
    }

    switch -Regex ($rawArchitecture) {
        'ARM64' { return 'arm64' }
        'AMD64|IA64' { return 'x64' }
        default { return 'x86' }
    }
}

function Get-DisplayHardwareInfo {
    $vendors = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $names = New-Object System.Collections.Generic.List[string]

    try {
        foreach ($adapter in @(Get-CimInstance Win32_VideoController -ErrorAction Stop)) {
            $name = [string]$adapter.Name
            $pnpId = [string]$adapter.PNPDeviceID
            if (-not [string]::IsNullOrWhiteSpace($name)) { [void]$names.Add("GPU: $name") }
            if ($pnpId -match 'VEN_10DE' -or $name -match 'NVIDIA') { [void]$vendors.Add('nvidia') }
            if ($pnpId -match 'VEN_1002' -or $name -match 'AMD|Radeon') { [void]$vendors.Add('amd') }
            if ($pnpId -match 'VEN_8086' -or $name -match 'Intel') { [void]$vendors.Add('intel') }
        }
    }
    catch { }

    try {
        foreach ($processor in @(Get-CimInstance Win32_Processor -ErrorAction Stop)) {
            $name = [string]$processor.Name
            $manufacturer = [string]$processor.Manufacturer
            if (-not [string]::IsNullOrWhiteSpace($name)) { [void]$names.Add("CPU: $name") }
            if ($manufacturer -match 'Intel|GenuineIntel' -or $name -match 'Intel') { [void]$vendors.Add('intel') }
            if ($manufacturer -match 'AMD|AuthenticAMD' -or $name -match 'AMD|Ryzen') { [void]$vendors.Add('amd') }
        }
    }
    catch { }

    return [pscustomobject]@{
        Vendors = @($vendors)
        Names = @($names | Select-Object -Unique)
    }
}

function Test-HasProperty {
    param(
        [Parameter(Mandatory = $true)]$Object,
        [Parameter(Mandatory = $true)][string]$Name
    )
    return $null -ne $Object.PSObject.Properties[$Name]
}

function Assert-Catalog {
    param([Parameter(Mandatory = $true)]$Catalog)

    if (-not (Test-HasProperty $Catalog 'schemaVersion') -or $Catalog.schemaVersion -ne 1) {
        throw 'packages.json: поддерживается только schemaVersion = 1.'
    }

    $keys = @{}
    foreach ($sectionName in @('essentials', 'browsers', 'apps', 'editors', 'passwordManagers', 'vpn', 'drivers')) {
        if (-not (Test-HasProperty $Catalog $sectionName)) {
            throw "packages.json: отсутствует раздел '$sectionName'."
        }

        foreach ($item in @($Catalog.$sectionName)) {
            foreach ($requiredProperty in @('key', 'name', 'description', 'installType')) {
                if (-not (Test-HasProperty $item $requiredProperty) -or [string]::IsNullOrWhiteSpace([string]$item.$requiredProperty)) {
                    throw "packages.json: у элемента в '$sectionName' отсутствует '$requiredProperty'."
                }
            }

            if ($keys.ContainsKey([string]$item.key)) {
                throw "packages.json: повторяющийся key '$($item.key)'."
            }
            $keys[[string]$item.key] = $true

            if ($item.installType -eq 'winget') {
                $hasIds = (Test-HasProperty $item 'packageIds') -or (Test-HasProperty $item 'packageIdsByArch')
                if (-not $hasIds) {
                    throw "packages.json: для '$($item.key)' не заданы packageIds."
                }
            }
            elseif ($item.installType -eq 'githubRelease') {
                if (-not (Test-HasProperty $item 'repository') -or $item.repository -notmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$') {
                    throw "packages.json: неверный GitHub repository у '$($item.key)'."
                }
                if (-not (Test-HasProperty $item 'assetRegexByArch')) {
                    throw "packages.json: отсутствует assetRegexByArch у '$($item.key)'."
                }
            }
            elseif ($item.installType -eq 'openUrl') {
                if (-not (Test-HasProperty $item 'url')) {
                    throw "packages.json: отсутствует url у '$($item.key)'."
                }
                $uri = $null
                if (-not [Uri]::TryCreate([string]$item.url, [UriKind]::Absolute, [ref]$uri) -or $uri.Scheme -ne 'https') {
                    throw "packages.json: у '$($item.key)' разрешены только абсолютные HTTPS-адреса."
                }
                if ($uri.Host -notin @('www.nvidia.com', 'www.amd.com', 'www.intel.com')) {
                    throw "packages.json: недоверенный host '$($uri.Host)' у '$($item.key)'."
                }
            }
            elseif ($item.installType -ne 'none') {
                throw "packages.json: неизвестный installType '$($item.installType)'."
            }
        }
    }

    if (@($Catalog.browsers).Count -lt 1) {
        throw 'packages.json: должен быть хотя бы один браузер.'
    }
    if (@($Catalog.browsers | Where-Object { $_.selected }).Count -ne 1) {
        throw 'packages.json: ровно один браузер должен иметь selected = true.'
    }
    if (@($Catalog.passwordManagers | Where-Object { $_.selected }).Count -ne 1) {
        throw 'packages.json: ровно один менеджер паролей должен иметь selected = true.'
    }
}

if (-not (Test-Path -LiteralPath $script:CatalogPath -PathType Leaf)) {
    throw "Не найден каталог пакетов: $($script:CatalogPath)"
}

$script:Catalog = Get-Content -LiteralPath $script:CatalogPath -Raw -Encoding UTF8 | ConvertFrom-Json
Assert-Catalog $script:Catalog
$script:Architecture = Get-SystemArchitecture
$script:DisplayHardware = Get-DisplayHardwareInfo

if ($ValidateOnly) {
    [pscustomobject]@{
        App = "$($script:AppName) $($script:AppVersion)"
        Catalog = $script:CatalogPath
        Architecture = $script:Architecture
        Essentials = @($script:Catalog.essentials).Count
        Browsers = @($script:Catalog.browsers).Count
        Apps = @($script:Catalog.apps).Count
        Editors = @($script:Catalog.editors).Count
        PasswordManagers = @($script:Catalog.passwordManagers).Count
        VpnClients = @($script:Catalog.vpn).Count
        DriverTools = @($script:Catalog.drivers).Count
        Result = 'OK'
    } | Format-List
    exit 0
}

if (-not $NoElevation -and -not $SmokeTest -and -not $DryRun -and -not (Test-IsAdministrator)) {
    $argumentList = @(
        '-NoProfile',
        '-ExecutionPolicy', 'Bypass',
        '-STA',
        '-File', ('"{0}"' -f $MyInvocation.MyCommand.Path)
    )
    Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList $argumentList | Out-Null
    exit 0
}

Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.Xaml
Add-Type -AssemblyName System.Windows.Forms

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        x:Name="MainWindow"
        Title="WinSetupMate"
        Width="1040" Height="760" MinWidth="900" MinHeight="650"
        WindowStartupLocation="CenterScreen"
        Background="#0B1020" Foreground="#F5F7FF"
        FontFamily="Segoe UI" FontSize="14">
    <Window.Resources>
        <SolidColorBrush x:Key="PanelBrush" Color="#121A2E"/>
        <SolidColorBrush x:Key="CardBrush" Color="#172138"/>
        <SolidColorBrush x:Key="MutedBrush" Color="#93A4C7"/>
        <SolidColorBrush x:Key="AccentBrush" Color="#6D7CFF"/>
        <SolidColorBrush x:Key="BorderBrush" Color="#253250"/>
        <Style TargetType="Button">
            <Setter Property="Foreground" Value="#F5F7FF"/>
            <Setter Property="Background" Value="#253250"/>
            <Setter Property="BorderThickness" Value="0"/>
            <Setter Property="Padding" Value="18,10"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="FontWeight" Value="SemiBold"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="ButtonBorder" Background="{TemplateBinding Background}" CornerRadius="8" Padding="{TemplateBinding Padding}">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="ButtonBorder" Property="Opacity" Value="0.88"/></Trigger>
                            <Trigger Property="IsEnabled" Value="False"><Setter TargetName="ButtonBorder" Property="Opacity" Value="0.35"/></Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <Style x:Key="PrimaryButton" TargetType="Button" BasedOn="{StaticResource {x:Type Button}}">
            <Setter Property="Background" Value="{StaticResource AccentBrush}"/>
        </Style>
        <Style TargetType="CheckBox">
            <Setter Property="Foreground" Value="#F5F7FF"/>
            <Setter Property="VerticalAlignment" Value="Center"/>
        </Style>
        <Style TargetType="RadioButton">
            <Setter Property="Foreground" Value="#F5F7FF"/>
            <Setter Property="VerticalAlignment" Value="Center"/>
        </Style>
        <Style TargetType="ScrollBar">
            <Setter Property="Background" Value="Transparent"/>
        </Style>
    </Window.Resources>

    <Grid>
        <Grid.ColumnDefinitions>
            <ColumnDefinition Width="240"/>
            <ColumnDefinition Width="*"/>
        </Grid.ColumnDefinitions>

        <Border Grid.Column="0" Background="#0E1528" BorderBrush="#1C2944" BorderThickness="0,0,1,0">
            <Grid Margin="24">
                <Grid.RowDefinitions>
                    <RowDefinition Height="Auto"/>
                    <RowDefinition Height="28"/>
                    <RowDefinition Height="*"/>
                    <RowDefinition Height="Auto"/>
                </Grid.RowDefinitions>
                <StackPanel>
                    <TextBlock Text="WinSetupMate" FontSize="24" FontWeight="Bold"/>
                    <TextBlock Text="После установки Windows" Foreground="{StaticResource MutedBrush}" Margin="0,4,0,0"/>
                </StackPanel>
                <StackPanel Grid.Row="2" x:Name="StepPanel">
                    <TextBlock x:Name="StepWelcome" Text="01  Проверка системы" Margin="0,9" FontWeight="SemiBold"/>
                    <TextBlock x:Name="StepEssentials" Text="02  Компоненты" Margin="0,9" FontWeight="SemiBold"/>
                    <TextBlock x:Name="StepBrowser" Text="03  Браузер" Margin="0,9" FontWeight="SemiBold"/>
                    <TextBlock x:Name="StepApps" Text="04  Приложения" Margin="0,9" FontWeight="SemiBold"/>
                    <TextBlock x:Name="StepDrivers" Text="05  Драйверы" Margin="0,9" FontWeight="SemiBold"/>
                    <TextBlock x:Name="StepReview" Text="06  Проверка" Margin="0,9" FontWeight="SemiBold"/>
                    <TextBlock x:Name="StepProgress" Text="07  Установка" Margin="0,9" FontWeight="SemiBold"/>
                </StackPanel>
                <StackPanel Grid.Row="3">
                    <TextBlock Text="v1.1.0" Foreground="{StaticResource MutedBrush}"/>
                    <TextBlock Text="Логи: ProgramData\WinSetupMate" Foreground="{StaticResource MutedBrush}" FontSize="11" Margin="0,4,0,0" TextWrapping="Wrap"/>
                </StackPanel>
            </Grid>
        </Border>

        <Grid Grid.Column="1" Margin="38,30,38,26">
            <Grid.RowDefinitions>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="18"/>
                <RowDefinition Height="*"/>
                <RowDefinition Height="18"/>
                <RowDefinition Height="Auto"/>
            </Grid.RowDefinitions>

            <StackPanel>
                <TextBlock x:Name="PageTitle" FontSize="29" FontWeight="Bold"/>
                <TextBlock x:Name="PageSubtitle" Foreground="{StaticResource MutedBrush}" Margin="0,6,0,0" TextWrapping="Wrap"/>
            </StackPanel>

            <Grid Grid.Row="2">
                <Grid x:Name="PageWelcome">
                    <Grid.RowDefinitions>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="16"/>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="16"/>
                        <RowDefinition Height="Auto"/>
                    </Grid.RowDefinitions>
                    <Border Background="{StaticResource CardBrush}" CornerRadius="12" Padding="22">
                        <StackPanel>
                            <TextBlock Text="Система готова к настройке" FontSize="19" FontWeight="SemiBold"/>
                            <TextBlock x:Name="SystemInfoText" Foreground="{StaticResource MutedBrush}" Margin="0,10,0,0" TextWrapping="Wrap"/>
                        </StackPanel>
                    </Border>
                    <Border Grid.Row="2" Background="{StaticResource CardBrush}" CornerRadius="12" Padding="22">
                        <Grid>
                            <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
                            <StackPanel>
                                <TextBlock Text="Windows Package Manager" FontSize="17" FontWeight="SemiBold"/>
                                <TextBlock x:Name="WingetStatusText" Foreground="{StaticResource MutedBrush}" Margin="0,7,16,0" TextWrapping="Wrap"/>
                            </StackPanel>
                            <Button x:Name="GetWingetButton" Grid.Column="1" Content="Установить App Installer" VerticalAlignment="Center"/>
                        </Grid>
                    </Border>
                    <Border Grid.Row="4" Background="#15233A" BorderBrush="#294568" BorderThickness="1" CornerRadius="10" Padding="18">
                        <TextBlock Text="Потребуется подключение к интернету. WinGet проверяет хэши установщиков. VPN-клиенты загружаются из закреплённых GitHub-репозиториев; перед запуском проверяется цифровая подпись, если она есть." TextWrapping="Wrap" Foreground="#BFD6FF"/>
                    </Border>
                </Grid>

                <Grid x:Name="PageEssentials" Visibility="Collapsed">
                    <ScrollViewer VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
                        <StackPanel x:Name="EssentialsPanel" Margin="0,0,10,0"/>
                    </ScrollViewer>
                </Grid>

                <Grid x:Name="PageBrowser" Visibility="Collapsed">
                    <ScrollViewer VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
                        <StackPanel x:Name="BrowsersPanel" Margin="0,0,10,0"/>
                    </ScrollViewer>
                </Grid>

                <Grid x:Name="PageApps" Visibility="Collapsed">
                    <ScrollViewer VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
                        <StackPanel Margin="0,0,10,0">
                            <TextBlock Text="Общение, игры и инструменты" FontSize="18" FontWeight="SemiBold" Margin="0,0,0,10"/>
                            <StackPanel x:Name="AppsPanel"/>
                            <TextBlock Text="Редакторы кода и IDE" FontSize="18" FontWeight="SemiBold" Margin="0,18,0,10"/>
                            <StackPanel x:Name="EditorsPanel"/>
                            <TextBlock Text="Менеджер паролей" FontSize="18" FontWeight="SemiBold" Margin="0,18,0,4"/>
                            <TextBlock Text="Выберите один вариант. Varlune и KeePassXC хранят базу локально." Foreground="{StaticResource MutedBrush}" Margin="0,0,0,10" TextWrapping="Wrap"/>
                            <StackPanel x:Name="PasswordManagersPanel"/>
                            <TextBlock Text="VPN / proxy-клиенты" FontSize="18" FontWeight="SemiBold" Margin="0,18,0,4"/>
                            <TextBlock Text="Клиент не включает сервер или подписку. Выберите только знакомый вам вариант." Foreground="{StaticResource MutedBrush}" Margin="0,0,0,10" TextWrapping="Wrap"/>
                            <StackPanel x:Name="VpnPanel"/>
                        </StackPanel>
                    </ScrollViewer>
                </Grid>

                <Grid x:Name="PageDrivers" Visibility="Collapsed">
                    <Grid.RowDefinitions>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="14"/>
                        <RowDefinition Height="*"/>
                    </Grid.RowDefinitions>
                    <Border Background="{StaticResource CardBrush}" CornerRadius="12" Padding="18">
                        <StackPanel>
                            <TextBlock Text="Обнаруженное оборудование" FontSize="17" FontWeight="SemiBold"/>
                            <TextBlock x:Name="DetectedHardwareText" Foreground="{StaticResource MutedBrush}" Margin="0,7,0,0" TextWrapping="Wrap"/>
                        </StackPanel>
                    </Border>
                    <ScrollViewer Grid.Row="2" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
                        <StackPanel x:Name="DriversPanel" Margin="0,0,10,0"/>
                    </ScrollViewer>
                </Grid>

                <Grid x:Name="PageReview" Visibility="Collapsed">
                    <Grid.RowDefinitions><RowDefinition Height="*"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
                    <Border Background="{StaticResource CardBrush}" CornerRadius="12" Padding="22">
                        <ScrollViewer VerticalScrollBarVisibility="Auto">
                            <TextBlock x:Name="ReviewText" TextWrapping="Wrap" LineHeight="23"/>
                        </ScrollViewer>
                    </Border>
                    <CheckBox x:Name="OpenWindowsUpdateCheck" Grid.Row="1" Margin="4,16,0,0" IsChecked="True" Content="После завершения открыть Windows Update для системных обновлений и DirectX 12"/>
                </Grid>

                <Grid x:Name="PageProgress" Visibility="Collapsed">
                    <Grid.RowDefinitions>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="14"/>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="14"/>
                        <RowDefinition Height="*"/>
                        <RowDefinition Height="14"/>
                        <RowDefinition Height="Auto"/>
                    </Grid.RowDefinitions>
                    <Border Background="{StaticResource CardBrush}" CornerRadius="12" Padding="20">
                        <StackPanel>
                            <TextBlock x:Name="CurrentTaskText" Text="Подготовка…" FontSize="18" FontWeight="SemiBold" TextWrapping="Wrap"/>
                            <TextBlock x:Name="ProgressSummaryText" Foreground="{StaticResource MutedBrush}" Margin="0,6,0,0"/>
                        </StackPanel>
                    </Border>
                    <ProgressBar x:Name="InstallProgressBar" Grid.Row="2" Height="12" Minimum="0" Maximum="100" Value="0" Foreground="{StaticResource AccentBrush}" Background="#23304B"/>
                    <TextBox x:Name="ProgressLogText" Grid.Row="4" IsReadOnly="True" AcceptsReturn="True" TextWrapping="Wrap" VerticalScrollBarVisibility="Auto" Background="#080D19" Foreground="#C9D4EF" BorderBrush="{StaticResource BorderBrush}" Padding="14" FontFamily="Consolas" FontSize="12"/>
                    <StackPanel Grid.Row="6" Orientation="Horizontal" HorizontalAlignment="Right">
                        <Button x:Name="OpenLogButton" Content="Открыть журнал" Margin="0,0,10,0" Visibility="Collapsed"/>
                        <Button x:Name="CancelInstallButton" Content="Отменить"/>
                    </StackPanel>
                </Grid>
            </Grid>

            <Grid Grid.Row="4">
                <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/><ColumnDefinition Width="10"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
                <Button x:Name="BackButton" Grid.Column="1" Content="Назад" MinWidth="105"/>
                <Button x:Name="NextButton" Grid.Column="3" Content="Далее" MinWidth="130" Style="{StaticResource PrimaryButton}"/>
            </Grid>
        </Grid>
    </Grid>
</Window>
'@

$xmlReader = New-Object System.Xml.XmlNodeReader ([xml]$xaml)
$script:Window = [Windows.Markup.XamlReader]::Load($xmlReader)

function Find-Control {
    param([Parameter(Mandatory = $true)][string]$Name)
    $control = $script:Window.FindName($Name)
    if ($null -eq $control) {
        throw "В XAML не найден элемент '$Name'."
    }
    return $control
}

$script:PageTitle = Find-Control 'PageTitle'
$script:PageSubtitle = Find-Control 'PageSubtitle'
$script:BackButton = Find-Control 'BackButton'
$script:NextButton = Find-Control 'NextButton'
$script:Pages = @(
    (Find-Control 'PageWelcome'),
    (Find-Control 'PageEssentials'),
    (Find-Control 'PageBrowser'),
    (Find-Control 'PageApps'),
    (Find-Control 'PageDrivers'),
    (Find-Control 'PageReview'),
    (Find-Control 'PageProgress')
)
$script:StepLabels = @(
    (Find-Control 'StepWelcome'),
    (Find-Control 'StepEssentials'),
    (Find-Control 'StepBrowser'),
    (Find-Control 'StepApps'),
    (Find-Control 'StepDrivers'),
    (Find-Control 'StepReview'),
    (Find-Control 'StepProgress')
)
$script:PageTitles = @(
    'Проверка системы',
    'Системные компоненты',
    'Выберите браузер',
    'Выберите приложения',
    'Драйверы оборудования',
    'Проверьте выбор',
    'Установка'
)
$script:PageSubtitles = @(
    'Мастер проверит окружение и подготовит безопасные источники установки.',
    'Рекомендуемый набор закрывает современные программы и большинство старых игр.',
    'Будет установлен один выбранный браузер. Браузер по умолчанию Windows попросит выбрать отдельно.',
    'Можно выбрать приложения, редакторы и один менеджер паролей. Уже установленные пакеты будут обновлены или пропущены.',
    'Показаны только инструменты производителей, обнаруженных по CPU и видеокартам.',
    'Ничего не начнётся, пока вы не нажмёте «Установить».',
    'Не выключайте компьютер. Отдельные GitHub-установщики могут запросить подтверждение.'
)
$script:CurrentPage = 0
$script:SelectionControls = @{}
$script:BrowserItemsByKey = @{}

function New-SelectionCard {
    param(
        [Parameter(Mandatory = $true)]$Item,
        [switch]$Radio,
        [string]$RadioGroup = 'DefaultChoice'
    )

    $border = New-Object System.Windows.Controls.Border
    $border.Background = [Windows.Media.BrushConverter]::new().ConvertFromString('#172138')
    $border.CornerRadius = New-Object System.Windows.CornerRadius(10)
    $border.Padding = New-Object System.Windows.Thickness(18, 14, 18, 14)
    $border.Margin = New-Object System.Windows.Thickness(0, 0, 0, 10)

    $grid = New-Object System.Windows.Controls.Grid
    $columnOne = New-Object System.Windows.Controls.ColumnDefinition
    $columnOne.Width = New-Object System.Windows.GridLength(34)
    $columnTwo = New-Object System.Windows.Controls.ColumnDefinition
    $columnTwo.Width = New-Object System.Windows.GridLength(1, [Windows.GridUnitType]::Star)
    [void]$grid.ColumnDefinitions.Add($columnOne)
    [void]$grid.ColumnDefinitions.Add($columnTwo)

    if ($Radio) {
        $selector = New-Object System.Windows.Controls.RadioButton
        $selector.GroupName = $RadioGroup
    }
    else {
        $selector = New-Object System.Windows.Controls.CheckBox
    }
    $selector.IsChecked = [bool]$Item.selected
    $selector.Tag = [string]$Item.key
    $selector.VerticalAlignment = [Windows.VerticalAlignment]::Center
    $isSupported = $true
    if ($Item.installType -eq 'githubRelease' -and (Test-HasProperty $Item 'assetRegexByArch')) {
        $isSupported = $null -ne $Item.assetRegexByArch.PSObject.Properties[$script:Architecture]
        if (-not $isSupported) {
            $selector.IsChecked = $false
            $selector.IsEnabled = $false
        }
    }
    [Windows.Controls.Grid]::SetColumn($selector, 0)
    [void]$grid.Children.Add($selector)

    $textPanel = New-Object System.Windows.Controls.StackPanel
    [Windows.Controls.Grid]::SetColumn($textPanel, 1)
    $title = New-Object System.Windows.Controls.TextBlock
    $title.Text = [string]$Item.name
    $title.FontSize = 16
    $title.FontWeight = [Windows.FontWeights]::SemiBold
    $description = New-Object System.Windows.Controls.TextBlock
    $description.Text = [string]$Item.description
    if (-not $isSupported) {
        $description.Text += " Недоступно для архитектуры $($script:Architecture)."
    }
    $description.Foreground = [Windows.Media.BrushConverter]::new().ConvertFromString('#93A4C7')
    $description.TextWrapping = [Windows.TextWrapping]::Wrap
    $description.Margin = New-Object System.Windows.Thickness(0, 5, 0, 0)
    [void]$textPanel.Children.Add($title)
    [void]$textPanel.Children.Add($description)
    [void]$grid.Children.Add($textPanel)

    $border.Child = $grid
    $script:SelectionControls[[string]$Item.key] = $selector
    return $border
}

function Test-DriverMatchesHardware {
    param([Parameter(Mandatory = $true)]$Item)

    if (@($script:DisplayHardware.Vendors).Count -eq 0) { return $true }
    if (-not (Test-HasProperty $Item 'vendors')) { return $true }
    foreach ($vendor in @($Item.vendors)) {
        if (@($script:DisplayHardware.Vendors) -contains [string]$vendor) { return $true }
    }
    return $false
}

$essentialsPanel = Find-Control 'EssentialsPanel'
foreach ($item in @($script:Catalog.essentials)) {
    [void]$essentialsPanel.Children.Add((New-SelectionCard -Item $item))
}

$browsersPanel = Find-Control 'BrowsersPanel'
foreach ($item in @($script:Catalog.browsers)) {
    $script:BrowserItemsByKey[[string]$item.key] = $item
    [void]$browsersPanel.Children.Add((New-SelectionCard -Item $item -Radio -RadioGroup 'BrowserChoice'))
}

$appsPanel = Find-Control 'AppsPanel'
foreach ($item in @($script:Catalog.apps)) {
    [void]$appsPanel.Children.Add((New-SelectionCard -Item $item))
}

$editorsPanel = Find-Control 'EditorsPanel'
foreach ($item in @($script:Catalog.editors)) {
    [void]$editorsPanel.Children.Add((New-SelectionCard -Item $item))
}

$passwordManagersPanel = Find-Control 'PasswordManagersPanel'
foreach ($item in @($script:Catalog.passwordManagers)) {
    [void]$passwordManagersPanel.Children.Add((New-SelectionCard -Item $item -Radio -RadioGroup 'PasswordManagerChoice'))
}

$vpnPanel = Find-Control 'VpnPanel'
foreach ($item in @($script:Catalog.vpn)) {
    [void]$vpnPanel.Children.Add((New-SelectionCard -Item $item))
}

$detectedHardwareText = Find-Control 'DetectedHardwareText'
if (@($script:DisplayHardware.Names).Count -gt 0) {
    $detectedHardwareText.Text = @($script:DisplayHardware.Names) -join [Environment]::NewLine
}
else {
    $detectedHardwareText.Text = 'Автоматическое определение не удалось. Показаны все официальные инструменты производителей.'
}

$driversPanel = Find-Control 'DriversPanel'
foreach ($item in @($script:Catalog.drivers)) {
    $card = New-SelectionCard -Item $item
    if (-not (Test-DriverMatchesHardware $item)) {
        $card.Visibility = [Windows.Visibility]::Collapsed
    }
    [void]$driversPanel.Children.Add($card)
}

function Get-SelectedBrowser {
    foreach ($item in @($script:Catalog.browsers)) {
        $control = $script:SelectionControls[[string]$item.key]
        if ($control.IsChecked -eq $true) {
            return $item
        }
    }
    return $null
}

function Get-SelectedFromSection {
    param([Parameter(Mandatory = $true)]$Section)
    $selected = New-Object System.Collections.ArrayList
    foreach ($item in @($Section)) {
        $control = $script:SelectionControls[[string]$item.key]
        if ($control.IsChecked -eq $true) {
            [void]$selected.Add($item)
        }
    }
    return @($selected)
}

function Get-PackageIdsForItem {
    param([Parameter(Mandatory = $true)]$Item)

    if (Test-HasProperty $Item 'packageIds') {
        return @($Item.packageIds)
    }
    if (Test-HasProperty $Item 'packageIdsByArch') {
        $property = $Item.packageIdsByArch.PSObject.Properties[$script:Architecture]
        if ($null -eq $property) {
            return @()
        }
        return @($property.Value)
    }
    return @()
}

function Get-AssetRegexForItem {
    param([Parameter(Mandatory = $true)]$Item)
    if (-not (Test-HasProperty $Item 'assetRegexByArch')) {
        return $null
    }
    $property = $Item.assetRegexByArch.PSObject.Properties[$script:Architecture]
    if ($null -eq $property) {
        return $null
    }
    return [string]$property.Value
}

function Get-InstallTasks {
    $tasks = New-Object System.Collections.ArrayList
    $logicalItems = New-Object System.Collections.ArrayList
    foreach ($item in (Get-SelectedFromSection $script:Catalog.essentials)) { [void]$logicalItems.Add($item) }

    $browser = Get-SelectedBrowser
    if ($null -ne $browser -and $browser.installType -ne 'none') {
        [void]$logicalItems.Add($browser)
    }
    foreach ($item in (Get-SelectedFromSection $script:Catalog.apps)) { [void]$logicalItems.Add($item) }
    foreach ($item in (Get-SelectedFromSection $script:Catalog.editors)) { [void]$logicalItems.Add($item) }
    foreach ($item in (Get-SelectedFromSection $script:Catalog.passwordManagers)) { [void]$logicalItems.Add($item) }
    foreach ($item in (Get-SelectedFromSection $script:Catalog.vpn)) { [void]$logicalItems.Add($item) }
    foreach ($item in (Get-SelectedFromSection $script:Catalog.drivers)) { [void]$logicalItems.Add($item) }

    foreach ($item in @($logicalItems)) {
        if ($item.installType -eq 'winget') {
            foreach ($packageId in (Get-PackageIdsForItem $item)) {
                [void]$tasks.Add([pscustomobject]@{
                    Name = [string]$item.name
                    Type = 'winget'
                    PackageId = [string]$packageId
                    Item = $item
                })
            }
        }
        elseif ($item.installType -eq 'githubRelease') {
            [void]$tasks.Add([pscustomobject]@{
                Name = [string]$item.name
                Type = 'githubRelease'
                PackageId = $null
                Item = $item
            })
        }
        elseif ($item.installType -eq 'openUrl') {
            [void]$tasks.Add([pscustomobject]@{
                Name = [string]$item.name
                Type = 'openUrl'
                PackageId = $null
                Item = $item
            })
        }
    }
    return @($tasks)
}

function Update-Review {
    $lines = New-Object System.Collections.Generic.List[string]

    [void]$lines.Add('СИСТЕМНЫЕ КОМПОНЕНТЫ')
    $essentials = Get-SelectedFromSection $script:Catalog.essentials
    if (@($essentials).Count -eq 0) {
        [void]$lines.Add('  — ничего не выбрано')
    }
    else {
        foreach ($item in $essentials) { [void]$lines.Add("  • $($item.name)") }
    }

    [void]$lines.Add('')
    [void]$lines.Add('БРАУЗЕР')
    $browser = Get-SelectedBrowser
    if ($null -eq $browser) {
        [void]$lines.Add('  — не выбран')
    }
    elseif ($browser.installType -eq 'none') {
        [void]$lines.Add("  • $($browser.name) — используется уже встроенный")
    }
    else {
        [void]$lines.Add("  • $($browser.name)")
    }

    [void]$lines.Add('')
    [void]$lines.Add('ПРИЛОЖЕНИЯ')
    $apps = Get-SelectedFromSection $script:Catalog.apps
    if (@($apps).Count -eq 0) { [void]$lines.Add('  — ничего не выбрано') }
    else { foreach ($item in $apps) { [void]$lines.Add("  • $($item.name)") } }

    [void]$lines.Add('')
    [void]$lines.Add('РЕДАКТОРЫ КОДА И IDE')
    $editors = Get-SelectedFromSection $script:Catalog.editors
    if (@($editors).Count -eq 0) { [void]$lines.Add('  — ничего не выбрано') }
    else { foreach ($item in $editors) { [void]$lines.Add("  • $($item.name)") } }

    [void]$lines.Add('')
    [void]$lines.Add('МЕНЕДЖЕР ПАРОЛЕЙ')
    $passwordManagers = Get-SelectedFromSection $script:Catalog.passwordManagers
    $passwordManager = @($passwordManagers | Select-Object -First 1)
    if ($passwordManager.Count -eq 0 -or $passwordManager[0].installType -eq 'none') {
        [void]$lines.Add('  — не устанавливать')
    }
    elseif ($passwordManager[0].installType -eq 'githubRelease') {
        [void]$lines.Add("  • $($passwordManager[0].name) — GitHub: $($passwordManager[0].repository)")
    }
    else {
        [void]$lines.Add("  • $($passwordManager[0].name)")
    }

    [void]$lines.Add('')
    [void]$lines.Add('VPN / PROXY-КЛИЕНТЫ')
    $vpn = Get-SelectedFromSection $script:Catalog.vpn
    if (@($vpn).Count -eq 0) { [void]$lines.Add('  — ничего не выбрано') }
    else {
        foreach ($item in $vpn) {
            [void]$lines.Add("  • $($item.name) — GitHub: $($item.repository)")
        }
    }

    [void]$lines.Add('')
    [void]$lines.Add('ДРАЙВЕРЫ')
    $drivers = Get-SelectedFromSection $script:Catalog.drivers
    if (@($drivers).Count -eq 0) { [void]$lines.Add('  — использовать Windows Update') }
    else { foreach ($item in $drivers) { [void]$lines.Add("  • $($item.name)") } }

    [void]$lines.Add('')
    [void]$lines.Add("Архитектура: $($script:Architecture). Задач установки: $(@(Get-InstallTasks).Count).")
    [void]$lines.Add('WinGet устанавливает пакеты в тихом режиме. GitHub-установщики откроются отдельно, а для некоторых драйверов мастер откроет официальный сайт производителя.')
    (Find-Control 'ReviewText').Text = $lines -join [Environment]::NewLine
}

function Show-Page {
    param([ValidateRange(0, 6)][int]$Index)

    for ($i = 0; $i -lt $script:Pages.Count; $i++) {
        $script:Pages[$i].Visibility = if ($i -eq $Index) { [Windows.Visibility]::Visible } else { [Windows.Visibility]::Collapsed }
        $script:StepLabels[$i].Foreground = if ($i -eq $Index) {
            [Windows.Media.BrushConverter]::new().ConvertFromString('#8E9AFF')
        }
        else {
            [Windows.Media.BrushConverter]::new().ConvertFromString('#93A4C7')
        }
    }

    $script:CurrentPage = $Index
    $script:PageTitle.Text = $script:PageTitles[$Index]
    $script:PageSubtitle.Text = $script:PageSubtitles[$Index]
    $script:BackButton.IsEnabled = ($Index -gt 0 -and $Index -lt 6 -and -not $script:InstallationRunning)

    if ($Index -eq 5) {
        Update-Review
        $script:NextButton.Content = 'Установить'
    }
    elseif ($Index -eq 6) {
        $script:BackButton.Visibility = [Windows.Visibility]::Collapsed
        $script:NextButton.Content = if ($script:InstallationFinished) { 'Закрыть' } else { 'Установка…' }
        $script:NextButton.IsEnabled = $script:InstallationFinished
    }
    else {
        $script:BackButton.Visibility = [Windows.Visibility]::Visible
        $script:NextButton.Content = 'Далее'
        $script:NextButton.IsEnabled = $true
    }
}

function Pump-Ui {
    [System.Windows.Forms.Application]::DoEvents()
}

function Initialize-Log {
    $logRoot = Join-Path $env:ProgramData $script:AppName
    $logDirectory = Join-Path $logRoot 'Logs'
    [void](New-Item -Path $logDirectory -ItemType Directory -Force)
    $script:LogFile = Join-Path $logDirectory ("install-{0}.log" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
    $header = @(
        "$($script:AppName) $($script:AppVersion)",
        "Started: $([DateTime]::Now.ToString('o'))",
        "Windows: $([Environment]::OSVersion.VersionString)",
        "Architecture: $($script:Architecture)",
        "DryRun: $DryRun",
        ''
    )
    $header | Set-Content -LiteralPath $script:LogFile -Encoding UTF8
}

function Write-FileLog {
    param([Parameter(Mandatory = $true)][string]$Message)
    if ($null -ne $script:LogFile) {
        $line = '[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss'), $Message
        Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8
    }
}

function Write-UiLog {
    param([Parameter(Mandatory = $true)][string]$Message)
    $logControl = Find-Control 'ProgressLogText'
    $line = '[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss'), $Message
    $logControl.AppendText($line + [Environment]::NewLine)
    $logControl.ScrollToEnd()
    Write-FileLog $Message
    Pump-Ui
}

function Convert-ExitCodeToHex {
    param([int]$ExitCode)
    $unsigned = [BitConverter]::ToUInt32([BitConverter]::GetBytes($ExitCode), 0)
    return ('0x{0:X8}' -f $unsigned)
}

function Invoke-ProcessCaptured {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [Parameter(Mandatory = $true)][string]$Arguments
    )

    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = $FilePath
    $startInfo.Arguments = $Arguments
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true

    $process = New-Object System.Diagnostics.Process
    $process.StartInfo = $startInfo
    [void]$process.Start()
    $script:CurrentProcess = $process
    $stdoutTask = $process.StandardOutput.ReadToEndAsync()
    $stderrTask = $process.StandardError.ReadToEndAsync()

    while (-not $process.HasExited) {
        if ($script:CancelRequested) {
            try { $process.Kill() } catch { }
            break
        }
        Pump-Ui
        Start-Sleep -Milliseconds 90
    }
    $process.WaitForExit()
    $script:CurrentProcess = $null

    $stdout = $stdoutTask.Result
    $stderr = $stderrTask.Result
    if (-not [string]::IsNullOrWhiteSpace($stdout)) { Write-FileLog ("STDOUT:`r`n" + $stdout.Trim()) }
    if (-not [string]::IsNullOrWhiteSpace($stderr)) { Write-FileLog ("STDERR:`r`n" + $stderr.Trim()) }

    return [pscustomobject]@{
        ExitCode = [int]$process.ExitCode
        StdOut = $stdout
        StdErr = $stderr
    }
}

function Invoke-WingetInstall {
    param([Parameter(Mandatory = $true)]$Task)

    if ($DryRun) {
        Start-Sleep -Milliseconds 250
        return [pscustomobject]@{ Success = $true; Message = "DRY RUN: winget $($Task.PackageId)" }
    }

    $winget = Get-Command 'winget.exe' -ErrorAction SilentlyContinue
    if ($null -eq $winget) {
        return [pscustomobject]@{ Success = $false; Message = 'WinGet не найден. Установите Microsoft App Installer.' }
    }

    $arguments = @(
        'install',
        '--id', ('"{0}"' -f $Task.PackageId),
        '--exact',
        '--silent',
        '--accept-package-agreements',
        '--accept-source-agreements',
        '--disable-interactivity',
        '--source', 'winget'
    ) -join ' '

    Write-FileLog "COMMAND: winget $arguments"
    $result = Invoke-ProcessCaptured -FilePath $winget.Source -Arguments $arguments
    $hexCode = Convert-ExitCodeToHex $result.ExitCode

    if ($result.ExitCode -eq 0) {
        return [pscustomobject]@{ Success = $true; Message = 'установлено или обновлено' }
    }
    if ($hexCode -eq '0x8A15002B') {
        return [pscustomobject]@{ Success = $true; Message = 'уже установлена актуальная версия' }
    }

    $detail = ($result.StdErr + "`n" + $result.StdOut).Trim()
    $lastLine = @($detail -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Last 1)
    if ($lastLine.Count -eq 0) { $lastLine = @('подробности записаны в журнал') }
    return [pscustomobject]@{ Success = $false; Message = "$hexCode — $($lastLine[0])" }
}

function Get-SafeDownloadDirectory {
    $downloadDirectory = Join-Path $env:TEMP "$($script:AppName)-Downloads"
    [void](New-Item -Path $downloadDirectory -ItemType Directory -Force)
    return $downloadDirectory
}

function Get-GitHubReleaseAsset {
    param([Parameter(Mandatory = $true)]$Item)

    $regex = Get-AssetRegexForItem $Item
    if ([string]::IsNullOrWhiteSpace($regex)) {
        throw "Для архитектуры '$($script:Architecture)' нет сборки $($Item.name)."
    }

    $apiUrl = "https://api.github.com/repos/$($Item.repository)/releases/latest"
    Write-FileLog "GitHub API: $apiUrl"
    $headers = @{
        'User-Agent' = "$($script:AppName)/$($script:AppVersion)"
        'Accept' = 'application/vnd.github+json'
    }
    $release = Invoke-RestMethod -Uri $apiUrl -Headers $headers -UseBasicParsing
    $matches = @($release.assets | Where-Object { $_.name -match $regex })
    if ($matches.Count -ne 1) {
        throw "Ожидался один asset '$regex', найдено: $($matches.Count)."
    }

    $asset = $matches[0]
    $uri = [Uri]$asset.browser_download_url
    $expectedPrefix = "/$($Item.repository)/releases/download/"
    if ($uri.Scheme -ne 'https' -or $uri.Host -ne 'github.com' -or -not $uri.AbsolutePath.StartsWith($expectedPrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw "GitHub вернул неожиданный адрес загрузки: $uri"
    }

    return [pscustomobject]@{
        Version = [string]$release.tag_name
        Name = [string]$asset.name
        Size = [long]$asset.size
        Url = [string]$asset.browser_download_url
        Digest = if (Test-HasProperty $asset 'digest') { [string]$asset.digest } else { $null }
    }
}

function Save-RemoteFile {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)][string]$Destination,
        [long]$ExpectedSize = 0
    )

    if ((Test-Path -LiteralPath $Destination -PathType Leaf) -and $ExpectedSize -gt 0) {
        $existing = Get-Item -LiteralPath $Destination
        if ($existing.Length -eq $ExpectedSize) {
            Write-UiLog "Используется ранее загруженный файл: $($existing.Name)"
            return
        }
        Remove-Item -LiteralPath $Destination -Force
    }

    $bitsCommand = Get-Command 'Start-BitsTransfer' -ErrorAction SilentlyContinue
    if ($null -ne $bitsCommand) {
        Import-Module BitsTransfer -ErrorAction Stop
        $job = Start-BitsTransfer -Source $Url -Destination $Destination -Asynchronous -DisplayName "$($script:AppName) download"
        try {
            while ($true) {
                $job = Get-BitsTransfer -Id $job.Id
                if ($job.JobState -eq 'Transferred') {
                    Complete-BitsTransfer -BitsJob $job
                    break
                }
                if ($job.JobState -in @('Error', 'TransientError')) {
                    throw "BITS: $($job.ErrorDescription)"
                }
                if ($script:CancelRequested) {
                    Remove-BitsTransfer -BitsJob $job
                    throw 'Загрузка отменена.'
                }
                if ($job.BytesTotal -gt 0) {
                    $percent = [math]::Round(($job.BytesTransferred / $job.BytesTotal) * 100)
                    (Find-Control 'ProgressSummaryText').Text = "Загрузка: $percent%"
                }
                Pump-Ui
                Start-Sleep -Milliseconds 180
            }
        }
        catch {
            try {
                $activeJob = Get-BitsTransfer -Id $job.Id -ErrorAction SilentlyContinue
                if ($null -ne $activeJob) { Remove-BitsTransfer -BitsJob $activeJob }
            }
            catch { }
            throw
        }
    }
    else {
        Invoke-WebRequest -Uri $Url -OutFile $Destination -UseBasicParsing
    }

    if (-not (Test-Path -LiteralPath $Destination -PathType Leaf)) {
        throw 'Файл не появился после загрузки.'
    }
    if ($ExpectedSize -gt 0 -and (Get-Item -LiteralPath $Destination).Length -ne $ExpectedSize) {
        throw 'Размер загруженного файла не совпадает с данными GitHub.'
    }
}

function Invoke-InteractiveInstaller {
    param([Parameter(Mandatory = $true)][string]$Path)

    $process = Start-Process -FilePath $Path -PassThru
    $script:CurrentProcess = $process
    while (-not $process.HasExited) {
        if ($script:CancelRequested) {
            try { $process.Kill() } catch { }
            break
        }
        Pump-Ui
        Start-Sleep -Milliseconds 100
    }
    $process.WaitForExit()
    $script:CurrentProcess = $null
    return [int]$process.ExitCode
}

function Invoke-GitHubReleaseInstall {
    param([Parameter(Mandatory = $true)]$Task)

    if ($DryRun) {
        Start-Sleep -Milliseconds 250
        return [pscustomobject]@{ Success = $true; Message = "DRY RUN: GitHub $($Task.Item.repository)" }
    }

    try {
        $asset = Get-GitHubReleaseAsset $Task.Item
        Write-UiLog "Найдена версия $($asset.Version): $($asset.Name)"
        $downloadDirectory = Get-SafeDownloadDirectory
        $safeName = [IO.Path]::GetFileName($asset.Name)
        $safeVersion = ([string]$asset.Version) -replace '[^A-Za-z0-9._-]', '_'
        $destination = Join-Path $downloadDirectory ("{0}-{1}-{2}" -f $Task.Item.key, $safeVersion, $safeName)
        Save-RemoteFile -Url $asset.Url -Destination $destination -ExpectedSize $asset.Size
        Write-FileLog "Downloaded: $($asset.Url) -> $destination"

        if (-not [string]::IsNullOrWhiteSpace($asset.Digest)) {
            if ($asset.Digest -notmatch '^sha256:([0-9a-fA-F]{64})$') {
                throw "GitHub вернул неподдерживаемый digest: $($asset.Digest)"
            }
            $expectedHash = $Matches[1].ToUpperInvariant()
            $actualHash = (Get-FileHash -LiteralPath $destination -Algorithm SHA256).Hash
            if ($actualHash -ne $expectedHash) {
                throw 'SHA-256 загруженного файла не совпадает с digest GitHub Release.'
            }
            Write-UiLog 'SHA-256 совпадает с digest GitHub Release.'
        }

        $signature = Get-AuthenticodeSignature -LiteralPath $destination
        if ($signature.Status -eq 'Valid') {
            Write-UiLog "Цифровая подпись действительна: $($signature.SignerCertificate.Subject)"
        }
        elseif ($signature.Status -eq 'NotSigned') {
            $answer = [Windows.MessageBox]::Show(
                "Установщик $($Task.Name) из репозитория $($Task.Item.repository) не имеет цифровой подписи. Источник — HTTPS-ссылка последнего GitHub Release. Продолжить?",
                $script:AppName,
                [Windows.MessageBoxButton]::YesNo,
                [Windows.MessageBoxImage]::Warning
            )
            if ($answer -ne [Windows.MessageBoxResult]::Yes) {
                return [pscustomobject]@{ Success = $false; Message = 'пользователь отклонил неподписанный установщик' }
            }
            Write-FileLog 'Authenticode: NotSigned; user approved.'
        }
        else {
            return [pscustomobject]@{ Success = $false; Message = "проверка подписи: $($signature.Status)" }
        }

        Write-UiLog 'Открыт отдельный установщик — завершите его, чтобы мастер продолжил.'
        $exitCode = Invoke-InteractiveInstaller -Path $destination
        if ($exitCode -eq 0) {
            return [pscustomobject]@{ Success = $true; Message = 'установщик завершён успешно' }
        }
        return [pscustomobject]@{ Success = $false; Message = "установщик вернул код $exitCode" }
    }
    catch {
        Write-FileLog ("GitHub install exception: " + $_.Exception.ToString())
        return [pscustomobject]@{ Success = $false; Message = $_.Exception.Message }
    }
}

function Invoke-OpenUrlTask {
    param([Parameter(Mandatory = $true)]$Task)

    if ($DryRun) {
        Start-Sleep -Milliseconds 250
        return [pscustomobject]@{ Success = $true; Message = "DRY RUN: открыть $($Task.Item.url)" }
    }

    try {
        Start-Process ([string]$Task.Item.url) | Out-Null
        Write-FileLog "Opened vendor URL: $($Task.Item.url)"
        return [pscustomobject]@{ Success = $true; Message = 'официальная страница производителя открыта' }
    }
    catch {
        return [pscustomobject]@{ Success = $false; Message = $_.Exception.Message }
    }
}

function Start-Installation {
    $tasks = @(Get-InstallTasks)
    $winget = Get-Command 'winget.exe' -ErrorAction SilentlyContinue
    $requiresWinget = @($tasks | Where-Object { $_.Type -eq 'winget' }).Count -gt 0
    if ($requiresWinget -and $null -eq $winget -and -not $DryRun) {
        [Windows.MessageBox]::Show(
            'WinGet не найден. Установите Microsoft App Installer и перезапустите мастер.',
            $script:AppName,
            [Windows.MessageBoxButton]::OK,
            [Windows.MessageBoxImage]::Error
        ) | Out-Null
        return
    }

    if ($tasks.Count -eq 0) {
        $answer = [Windows.MessageBox]::Show(
            'Не выбрано ни одной задачи установки. Всё равно открыть Windows Update и завершить?',
            $script:AppName,
            [Windows.MessageBoxButton]::YesNo,
            [Windows.MessageBoxImage]::Question
        )
        if ($answer -ne [Windows.MessageBoxResult]::Yes) { return }
    }

    Initialize-Log
    $script:InstallationRunning = $true
    $script:InstallationFinished = $false
    $script:CancelRequested = $false
    (Find-Control 'ProgressLogText').Clear()
    (Find-Control 'CancelInstallButton').IsEnabled = $true
    (Find-Control 'OpenLogButton').Visibility = [Windows.Visibility]::Collapsed
    Show-Page 6
    Write-UiLog "Начало установки. Задач: $($tasks.Count)."

    $successCount = 0
    $failedCount = 0
    $completedCount = 0
    foreach ($task in $tasks) {
        if ($script:CancelRequested) { break }
        $completedCount++
        (Find-Control 'CurrentTaskText').Text = "$($task.Name)"
        $detail = switch ($task.Type) {
            'winget' { $task.PackageId }
            'githubRelease' { $task.Item.repository }
            'openUrl' { ([Uri]$task.Item.url).Host }
        }
        (Find-Control 'ProgressSummaryText').Text = "Задача $completedCount из $($tasks.Count): $detail"
        (Find-Control 'InstallProgressBar').Value = if ($tasks.Count -gt 0) { (($completedCount - 1) / $tasks.Count) * 100 } else { 0 }
        Write-UiLog "Установка: $($task.Name) [$detail]"

        switch ($task.Type) {
            'winget' { $result = Invoke-WingetInstall $task }
            'githubRelease' { $result = Invoke-GitHubReleaseInstall $task }
            'openUrl' { $result = Invoke-OpenUrlTask $task }
        }

        if ($result.Success) {
            $successCount++
            Write-UiLog "Готово: $($task.Name) — $($result.Message)."
        }
        else {
            $failedCount++
            Write-UiLog "Ошибка: $($task.Name) — $($result.Message)."
        }
        (Find-Control 'InstallProgressBar').Value = if ($tasks.Count -gt 0) { ($completedCount / $tasks.Count) * 100 } else { 100 }
    }

    $script:InstallationRunning = $false
    $script:InstallationFinished = $true
    (Find-Control 'CancelInstallButton').IsEnabled = $false
    (Find-Control 'OpenLogButton').Visibility = [Windows.Visibility]::Visible
    $script:NextButton.Content = 'Закрыть'
    $script:NextButton.IsEnabled = $true
    (Find-Control 'InstallProgressBar').Value = 100

    if ($script:CancelRequested) {
        (Find-Control 'CurrentTaskText').Text = 'Установка отменена'
        (Find-Control 'ProgressSummaryText').Text = "Успешно: $successCount; ошибок: $failedCount."
        Write-UiLog 'Операция остановлена пользователем.'
    }
    else {
        (Find-Control 'CurrentTaskText').Text = if ($failedCount -eq 0) { 'Настройка завершена' } else { 'Завершено с ошибками' }
        (Find-Control 'ProgressSummaryText').Text = "Успешно: $successCount; ошибок: $failedCount."
        Write-UiLog "Итог: успешно $successCount, ошибок $failedCount."

        if ((Find-Control 'OpenWindowsUpdateCheck').IsChecked -eq $true -and -not $DryRun) {
            try {
                Start-Process 'ms-settings:windowsupdate' | Out-Null
                Write-UiLog 'Открыт раздел Windows Update.'
            }
            catch {
                Write-UiLog "Не удалось открыть Windows Update: $($_.Exception.Message)"
            }
        }
    }
}

try {
    $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
    $osDescription = "$($os.Caption), версия $($os.Version), сборка $($os.BuildNumber)"
}
catch {
    $osDescription = [Environment]::OSVersion.VersionString
}
$adminText = if (Test-IsAdministrator) { 'права администратора получены' } else { 'без прав администратора' }
(Find-Control 'SystemInfoText').Text = "$osDescription`nАрхитектура: $($script:Architecture); $adminText."

$wingetCommand = Get-Command 'winget.exe' -ErrorAction SilentlyContinue
if ($null -ne $wingetCommand) {
    try { $wingetVersion = (& $wingetCommand.Source --version 2>$null | Select-Object -First 1) } catch { $wingetVersion = 'версия не определена' }
    (Find-Control 'WingetStatusText').Text = "WinGet найден: $wingetVersion. Пакеты будут устанавливаться по точным идентификаторам."
    (Find-Control 'GetWingetButton').Visibility = [Windows.Visibility]::Collapsed
}
else {
    (Find-Control 'WingetStatusText').Text = 'WinGet не найден. Нажмите кнопку, установите Microsoft App Installer, затем перезапустите мастер.'
    (Find-Control 'GetWingetButton').Visibility = [Windows.Visibility]::Visible
}

(Find-Control 'GetWingetButton').Add_Click({
    try { Start-Process 'ms-windows-store://pdp/?ProductId=9NBLGGH4NNS1' | Out-Null }
    catch { Start-Process 'https://aka.ms/getwinget' | Out-Null }
})

$script:BackButton.Add_Click({
    if ($script:CurrentPage -gt 0 -and -not $script:InstallationRunning) {
        Show-Page ($script:CurrentPage - 1)
    }
})

$script:NextButton.Add_Click({
    if ($script:InstallationFinished -and $script:CurrentPage -eq 6) {
        $script:Window.Close()
        return
    }
    if ($script:InstallationRunning) { return }

    if ($script:CurrentPage -eq 2 -and $null -eq (Get-SelectedBrowser)) {
        [Windows.MessageBox]::Show('Выберите браузер или вариант Microsoft Edge.', $script:AppName, 'OK', 'Information') | Out-Null
        return
    }
    if ($script:CurrentPage -eq 5) {
        Start-Installation
        return
    }
    if ($script:CurrentPage -lt 6) {
        Show-Page ($script:CurrentPage + 1)
    }
})

(Find-Control 'CancelInstallButton').Add_Click({
    if ($script:InstallationRunning) {
        $answer = [Windows.MessageBox]::Show(
            'Остановить текущую установку? Уже установленные программы останутся в системе.',
            $script:AppName,
            [Windows.MessageBoxButton]::YesNo,
            [Windows.MessageBoxImage]::Question
        )
        if ($answer -eq [Windows.MessageBoxResult]::Yes) {
            $script:CancelRequested = $true
            (Find-Control 'CancelInstallButton').IsEnabled = $false
        }
    }
})

(Find-Control 'OpenLogButton').Add_Click({
    if ($null -ne $script:LogFile -and (Test-Path -LiteralPath $script:LogFile)) {
        Start-Process 'notepad.exe' -ArgumentList ('"{0}"' -f $script:LogFile) | Out-Null
    }
})

$script:Window.Add_Closing({
    param($sender, $eventArgs)
    if ($script:InstallationRunning) {
        $answer = [Windows.MessageBox]::Show(
            'Установка ещё выполняется. Остановить её и закрыть мастер?',
            $script:AppName,
            [Windows.MessageBoxButton]::YesNo,
            [Windows.MessageBoxImage]::Warning
        )
        if ($answer -ne [Windows.MessageBoxResult]::Yes) {
            $eventArgs.Cancel = $true
        }
        else {
            $script:CancelRequested = $true
            if ($null -ne $script:CurrentProcess) {
                try { $script:CurrentProcess.Kill() } catch { }
            }
        }
    }
})

Show-Page 0

if ($SmokeTest) {
    $requiredControls = @(
        'PageWelcome', 'PageEssentials', 'PageBrowser', 'PageApps', 'PageDrivers', 'PageReview', 'PageProgress',
        'EssentialsPanel', 'BrowsersPanel', 'AppsPanel', 'EditorsPanel', 'PasswordManagersPanel',
        'VpnPanel', 'DriversPanel', 'DetectedHardwareText', 'ReviewText', 'ProgressLogText'
    )
    foreach ($name in $requiredControls) { [void](Find-Control $name) }
    $defaultTasks = @(Get-InstallTasks)
    $dryRunTaskCount = 0
    if ($DryRun) {
        foreach ($task in $defaultTasks) {
            $result = switch ($task.Type) {
                'winget' { Invoke-WingetInstall $task }
                'githubRelease' { Invoke-GitHubReleaseInstall $task }
                'openUrl' { Invoke-OpenUrlTask $task }
            }
            if (-not $result.Success) {
                throw "Dry-run завершился ошибкой для '$($task.Name)': $($result.Message)"
            }
            $dryRunTaskCount++
        }
    }
    [pscustomobject]@{
        Xaml = 'OK'
        SelectionControls = $script:SelectionControls.Count
        InstallTasksWithDefaults = $defaultTasks.Count
        DryRunTasks = $dryRunTaskCount
        Architecture = $script:Architecture
        Result = 'OK'
    } | Format-List
    $script:Window.Close()
    exit 0
}

[void]$script:Window.ShowDialog()
