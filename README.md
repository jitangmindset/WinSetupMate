# WinSetupMate

WinSetupMate — графический post-install мастер для чистой Windows 10/11. Он помогает поставить системные runtime-компоненты, выбрать браузер и установить основные приложения без поиска установщиков по разным сайтам.

## Быстрый старт

1. Распакуйте всю папку `WinSetupMate`.
2. Запустите `Start WinSetupMate.cmd` двойным щелчком.
3. Подтвердите запрос контроля учётных записей Windows.
4. Пройдите шесть коротких шагов и проверьте итоговый список.
5. Нажмите «Установить».

Не запускайте один `WinSetupMate.ps1` отдельно от `packages.json`: каталог должен лежать рядом со скриптом.

## Что умеет версия 1.0

- Устанавливает Visual C++ Redistributable 2010, 2012, 2013 и 2015–2022 в подходящих 32-/64-битных вариантах.
- Устанавливает legacy-библиотеки DirectX June 2010 для старых игр.
- Устанавливает .NET 8 Desktop Runtime.
- Предлагает Microsoft Edge, Google Chrome, Mozilla Firefox, Brave или Opera.
- Предлагает Telegram Desktop, Discord, Steam и 7-Zip.
- Может загрузить v2RayTUN и Happ Proxy Utility из заданных GitHub Releases.
- Продолжает очередь после ошибки отдельного пакета и показывает итог.
- Поддерживает отмену, безопасный повторный запуск и подробный журнал.

## Важные пояснения

DirectX 12 является компонентом Windows и обновляется через Windows Update. Пакет `Microsoft.DirectX` в мастере добавляет старые библиотеки D3DX/XAudio, которые всё ещё требуются некоторым играм; он не «заменяет» DirectX 12. После завершения мастер по умолчанию открывает Windows Update.

WinSetupMate не пытается самовольно назначить браузер по умолчанию. В актуальных версиях Windows пользователь подтверждает это в «Параметры → Приложения → Приложения по умолчанию».

v2RayTUN и Happ — клиенты для подключения, а не готовые VPN-сервисы. Для работы нужна собственная конфигурация, сервер или подписка. Их установщики запускаются интерактивно, чтобы пользователь видел все запросы и условия.

## Источники и безопасность

Обычные программы ставятся по точным идентификаторам WinGet. Windows Package Manager получает актуальный manifest, проверяет хэш установщика и запускает его в тихом режиме.

VPN/proxy-клиенты загружаются только из репозиториев, закреплённых в `packages.json`:

- `DigneZzZ/v2raytun`
- `Happ-proxy/happ-desktop`

Мастер проверяет, что ссылка получена из последнего GitHub Release нужного репозитория, сверяет размер файла с GitHub API и проверяет Authenticode. Для неподписанного файла требуется отдельное подтверждение пользователя; файл с ошибочной или недоверенной подписью не запускается.

Не используйте изменённый `packages.json` из неизвестного источника.

## Системные требования

- Windows 10 или Windows 11.
- Windows PowerShell 5.1 (входит в Windows).
- Microsoft App Installer / WinGet.
- Права администратора.
- Доступ в интернет к WinGet, GitHub и сайтам издателей.

Если WinGet отсутствует, первый экран предлагает открыть официальную страницу Microsoft App Installer. После его установки перезапустите мастер.

## Журналы

Каждый запуск установки создаёт новый файл:

```text
%ProgramData%\WinSetupMate\Logs\install-YYYYMMDD-HHMMSS.log
```

Журнал содержит команды, коды завершения, вывод WinGet и адреса GitHub-загрузок. Пароли и VPN-конфигурации мастер не запрашивает и не записывает.

## Настройка каталога

`packages.json` отделён от интерфейса. В нём можно менять начальный выбор или добавлять пакеты с `installType: "winget"` и точным `packageIds`. Для GitHub Releases нужно явно задать репозиторий и регулярное выражение имени asset для каждой поддерживаемой архитектуры.

Перед распространением изменённого каталога выполните проверки:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\WinSetupMate.ps1 -ValidateOnly
powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File .\WinSetupMate.ps1 -SmokeTest -NoElevation
```

Первый режим проверяет схему каталога, второй дополнительно создаёт WPF-интерфейс и проверяет обязательные элементы, не устанавливая программы.

## Ограничения

- Это online-installer: offline-кэш установщиков в версию 1.0 не входит.
- Доступность конкретного пакета зависит от источника WinGet и региона.
- Инсталляторы VPN-клиентов управляют своими сетевыми драйверами самостоятельно.
- Мастер не отключает Defender, UAC, Windows Update и другие защитные механизмы Windows.

## Официальные справочные страницы

- [Windows Package Manager](https://learn.microsoft.com/windows/package-manager/)
- [Последние поддерживаемые Visual C++ Redistributable](https://learn.microsoft.com/cpp/windows/latest-supported-vc-redist)
- [DirectX End-User Runtime Web Installer](https://www.microsoft.com/download/details.aspx?id=35)
- [v2RayTUN Releases](https://github.com/DigneZzZ/v2raytun/releases)
- [Happ Desktop Releases](https://github.com/Happ-proxy/happ-desktop/releases)

