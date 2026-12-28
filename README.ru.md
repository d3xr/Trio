[🇺🇸 English](README.md) | [🇷🇺 Русский](README.ru.md)

# Trio+ 1.1.0 Frosty

Trio+ — независимый форк [Trio 1.1.0 Frosty](https://github.com/nightscout/Trio/tree/v1.1.0), открытой системы автоматической подачи инсулина для iPhone. В Trio+ добавлены драйвер помпы **[Walnut](https://github.com/d3xr/walnut)** и четыре варианта подключения сенсоров. Приложение получает показания по Bluetooth напрямую. Отдельное приложение для передачи данных не нужно. Для Ottai по-прежнему понадобится аккаунт производителя, чтобы получить ключи Bluetooth.

[Собрать через браузер](#browser-build) · [Собрать в Xcode](#xcode) · [Обновить код из Trio](DOCS/UPSTREAM_SYNC.md)

## Перед подключением помпы

> [!WARNING]
> Все четыре новых варианта подключения CGM экспериментальные и предназначены для изолированного стенда. В этой версии мы не подтвердили их работу с физическими сенсорами.
>
> **Начинайте в Open Loop, с выключенным автоконтуром.** В этом режиме Trio+ показывает рекомендации, а помпа продолжает работать по своей программе. Trio+ — экспериментальный DIY-проект с открытым кодом. Авторы не дают гарантий и не заявляют, что Trio+ прошёл регистрацию как медицинское изделие. Вы сами собираете и проверяете приложение и отвечаете за его использование. Ошибка сенсора, обрыв связи или неверная настройка могут привести к опасному избытку или нехватке инсулина.
>
> Для первой проверки используйте симулятор или отдельную помпу, не подключённую к человеку. Сверяйте показания сенсора с [глюкометром](https://www.niddk.nih.gov/health-information/diabetes/overview/managing-diabetes/continuous-glucose-monitoring), особенно если они расходятся с самочувствием. Проверьте профиль и историю помпы, подготовьте запасной способ введения инсулина. Изменения терапии обсудите с врачом. Рассматривайте переход к Closed Loop только после собственной проверки всей системы. [Как работают режимы контура](https://triodocs.org/configuration/settings/closed-loop/) · [Что держать под рукой на случай сбоя помпы](https://www.fda.gov/medical-devices/infusion-pumps/insulin-pumps-tips-using-your-insulin-pump-home)

**Продление сенсора предназначено только для стендовых испытаний.** У проекта нет клинического подтверждения точности после штатных 14 суток для GS1 и 15 суток для Ottai. Даже если сенсор продолжает передавать данные, показания могут быть неверными. В Closed Loop они могут повлиять на подачу инсулина.

**Выключение продления GS1 не отключает автоконтур.** Сборка 51 блокирует новые показания сверх срока и повторно проверяет данные в очереди перед записью. Уже сохранённая история остаётся доступной. В отдельном тесте трёх свежих показаний из истории хватило, чтобы после выключения продления приложение в Closed Loop отправило виртуальной помпе команды на временный базал и микроболюс.

## Какие устройства добавились

В меню **Add CGM** раздел новых драйверов называется **Trio++ CGM (experimental)**.

Для подключения помпы откройте **Add Pump → Walnut**. В меню **Add CGM** обе версии Ottai находятся в карточке **Ottai**. Для китайского GS1 выберите **Sibionics GS1**, а для AiDex X, LinX и LumiFlex — **AiDex**.

| Устройство | Возможности | Что важно знать |
| --- | --- | --- |
| **Walnut** | Помпа каждые пять минут передаёт по Bluetooth Low Energy (BLE) сигнал `0xA5`. В ответ Trio+ считывает данные в фоне. Драйвер учитывает базал и смену суточных счётчиков в полночь, поддерживает временный базал (TBR), болюсы и автоматические микроболюсы (SMB). | Если связь оборвалась и результат команды неизвестен, Walnut сверяет её с историей помпы. Это снижает риск повторной подачи. При сомнениях проверьте историю на самой помпе. |
| **Ottai Global M8 / Syai** | Войдите в аккаунт, чтобы получить ключи Bluetooth. Введите ID сенсора или вставьте текст QR-кода. Можно запустить новый сенсор, сменить его или восстановить подключение к действующему. | Новый M8 запускается через Ottai Global. Выгрузка в Syai по умолчанию выключена. Нужен аккаунт Syai с привязанным сенсором. При подтверждении запуска приложение запрашивает **до 30 суток всего**. Для активного сенсора запрос доступен отдельно. Сенсор может остановиться раньше. |
| **Ottai CN** | Вход по SMS на номер +86, смена сенсора по ID или тексту QR-кода. Доступен тот же экспериментальный запрос на продление, что и у Global. | Эта сборка не может разбудить спящий сенсор по NFC. Потребуются отдельный профиль подписи и включение кода NFC, который исключён из этой сборки. |
| **Sibionics GS1 CN** (AA55/V115G) | Введите код сенсора, выберите устройство поблизости и сверьте MAC-адрес. GS1Native рассчитывает глюкозу на самом iPhone. Чтение после 14 суток включается отдельно для каждого сенсора. | Первый запрос истории может запустить новый сенсор. Переключатель продления меняет только приём данных в Trio+. |
| **AiDex X / LinX / LumiFlex** | Поиск по BLE или ввод серийного номера, просмотр напряжения и возраста сенсора, восстановление сессии, сброс и отвязка. | **Reset** стирает память сенсора. После подтверждения нового старта нужен двухчасовой прогрев. После **Unpair** подключитесь заново вручную. |

## Экраны Trio+

Снимки сделаны в симуляторе iOS из проекта сборки 51. График построен штатным Glucose Simulator. Нажмите на снимок, чтобы открыть его в полном размере.

| Главный экран и статус контура | Драйвер Walnut | Выбор сенсора |
| :---: | :---: | :---: |
| [<img src="DOCS/images/home.png" alt="График глюкозы и статус контура на главном экране Trio+" width="220">](DOCS/images/home.png) | [<img src="DOCS/images/walnut.png" alt="Драйвер помпы Walnut" width="220">](DOCS/images/walnut.png) | [<img src="DOCS/images/sources.png" alt="Список встроенных источников глюкозы" width="220">](DOCS/images/sources.png) |

| Ottai Global M8 | Ottai CN | Sibionics GS1 CN | Семейство AiDex |
| :---: | :---: | :---: | :---: |
| [<img src="DOCS/images/ottai.png" alt="Настройка Ottai Global M8" width="165">](DOCS/images/ottai.png) | [<img src="DOCS/images/ottai-cn.png" alt="Настройка Ottai CN" width="165">](DOCS/images/ottai-cn.png) | [<img src="DOCS/images/gs1.png" alt="Настройка Sibionics GS1 CN" width="165">](DOCS/images/gs1.png) | [<img src="DOCS/images/aidex.png" alt="Настройка AiDex X, LinX и LumiFlex" width="165">](DOCS/images/aidex.png) |

### Управление сессиями

В этих кадрах открыты отключённые демосессии с вымышленными идентификаторами. Данные от физических сенсоров не поступали. На экране GS1 показано предупреждение перед включением продления. Выбрана отмена.

| Срок Ottai Global | Срок Ottai CN | Продление GS1 | Сброс и отвязка AiDex |
| :---: | :---: | :---: | :---: |
| [<img src="DOCS/images/ottai-settings.png" alt="Срок Ottai Global" width="165">](DOCS/images/ottai-settings.png) | [<img src="DOCS/images/ottai-cn-settings.png" alt="Срок Ottai CN" width="165">](DOCS/images/ottai-cn-settings.png) | [<img src="DOCS/images/gs1-settings.png" alt="Продление GS1" width="165">](DOCS/images/gs1-settings.png) | [<img src="DOCS/images/aidex-settings.png" alt="Сброс и отвязка AiDex" width="165">](DOCS/images/aidex-settings.png) |

| Подключение Walnut | Сессия Ottai CN, выгрузка Syai недоступна | Предупреждение GS1 |
| :---: | :---: | :---: |
| [<img src="DOCS/images/walnut-setup.png" alt="Подключение Walnut" width="220">](DOCS/images/walnut-setup.png) | [<img src="DOCS/images/ottai-cn-session.png" alt="Сессия Ottai CN, выгрузка Syai недоступна" width="220">](DOCS/images/ottai-cn-session.png) | [<img src="DOCS/images/gs1-warning.png" alt="Предупреждение GS1" width="220">](DOCS/images/gs1-warning.png) |

## Browser Build

GitHub Actions соберёт приложение и загрузит его в TestFlight. Для этого нужны аккаунт GitHub, платное участие в Apple Developer Program и приложение TestFlight на iPhone. Можно обойтись без Mac. Все формы Apple и GitHub разобраны в [подробной инструкции](fastlane/testflight.md).

1. Откройте [d3xr/Trio](https://github.com/d3xr/Trio) и нажмите **Fork**. Оставьте название **Trio**. Убедитесь, что в ветке `main` есть `TrioPlusCGM` и `Vendor/Walnut`. Разрешите запуск сборок на вкладке **Actions**.
2. Создайте **пустой закрытый** репозиторий `Match-Secrets` у того же владельца или используйте уже существующий закрытый репозиторий. В своём форке откройте **Settings → Secrets and variables → Actions → New repository secret**. По одному добавьте шесть секретов из таблицы. Не вставляйте их значения в код, файлы сборки или скриншоты.

   | Что понадобится | Имена секретов |
   | --- | --- |
   | Идентификатор команды Apple Developer | `TEAMID` |
   | Данные ключа API App Store Connect | `FASTLANE_ISSUER_ID`, `FASTLANE_KEY_ID`, `FASTLANE_KEY` |
   | Токен GitHub и пароль для хранилища сертификатов | `GH_PAT`, `MATCH_PASSWORD` |

3. На вкладке **Actions** выберите **1. Validate Secrets → Run workflow** и ветку `main`. Дождитесь зелёной отметки. Так же запустите **2. Add Identifiers**.
4. В [Apple Developer](https://developer.apple.com/account/resources/identifiers/list) создайте или найдите группу `group.org.nightscout.TEAMID.trio.trio-app-group`. Вместо `TEAMID` подставьте свой Team ID. Привяжите группу к **Trio**, **Trio Watch App** и **Trio Watch Complication**. Для **Trio** включите **Time Sensitive Notifications**.
5. В [App Store Connect](https://appstoreconnect.apple.com/apps) создайте или найдите приложение iOS с идентификатором `org.nightscout.TEAMID.trio`. Перед первой сборкой запустите **3. Create Certificates**. Этот шаг может создать или обновить сертификаты и профили подписи.
6. В **Actions → 4. Build Trio → Run workflow** выберите `main`. В журнале проверьте, что GitHub загрузил сабмодуль Walnut, сверил контрольные суммы GS1Native и отправил приложение в TestFlight. Сборка запускается вручную и берёт код из выбранной ветки. Изменения из исходного Trio автоматически не добавляются.
7. **Сохраните резервную копию и используйте отдельный тестовый телефон.** При совпадении идентификатора TestFlight может заменить уже установленное приложение Trio. Когда Apple обработает сборку, добавьте её и свою учётную запись в [группу внутреннего тестирования](https://developer.apple.com/help/app-store-connect/test-a-beta-version/add-internal-testers). Примите приглашение в TestFlight, установите приложение и проверьте режим контура и список устройств. Запустите новую сборку заранее, пока не истекли [90 дней действия текущей](https://developer.apple.com/help/app-store-connect/test-a-beta-version/testflight-overview/).

## Xcode

Проверено с Xcode 27.0. Для iPhone нужна iOS 17.6 или новее. Если у вас уже есть файл переопределений от Trio, скрипт сохранит его и подскажет, как добавить недостающую привязку команды.

1. Установите Xcode на Mac, запустите его и войдите в свой аккаунт Apple Developer в **Xcode → Settings → Accounts**. В Терминале перейдите в каталог, где хотите хранить проект.
2. Выполните команды по порядку. Когда скрипт запросит **Team ID**, введите идентификатор своей команды Apple. Скрипт запишет параметр `DEVELOPER_TEAM` в локальный файл `ConfigOverride.xcconfig`. Не добавляйте этот файл в Git.

   ```sh
   export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
   git clone --recursive --branch main https://github.com/d3xr/Trio.git
   cd Trio
   ./TrioPlusCGM/scripts/fetch-gs1native.sh
   ./scripts/configure-signing.sh
   ./scripts/verify-trio-plus.sh
   open Trio.xcworkspace
   ```

3. Убедитесь, что проверка прошла. В Xcode выберите схему **Trio**. На вкладке **Signing & Capabilities** проверьте свою команду и группу приложений Trio. Если вы уже собирали Trio с тем же Team ID, идентификаторы приложений могут совпасть. Сделайте резервную копию данных и используйте отдельный тестовый телефон, чтобы не заменить установленное приложение.
4. Подключите и разблокируйте iPhone. Подтвердите доверие к Mac и при необходимости включите [режим разработчика](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device/). Выберите iPhone в Xcode и нажмите **Product → Run**. При первом запуске убедитесь, что выбран **Open Loop**, затем проверьте списки **Add Pump** и **Add CGM**.

**Откуда берётся GS1Native.** В Git этого бинарного модуля нет. При сборке через браузер GitHub сам запускает тот же [скрипт загрузки](TrioPlusCGM/scripts/fetch-gs1native.sh), что и в инструкции для Mac. Скрипт скачивает закреплённую версию из [xdrip-plus](https://github.com/d3xr/xdrip-plus) и сверяет SHA-256 каждого файла со [списком контрольных сумм](TrioPlusCGM/scripts/gs1native.lock.json). Без модуля Xcode может скомпилировать проект, но GS1 не выдаст показаний. При ошибке проверки остановите сборку.

## Что изменилось и что проверили

Файлы расчётов [oref1](trio-oref/) и [OpenAPSSwift](Trio/Sources/APS/OpenAPSSwift/) совпадают с исходным Trio v1.1.0. Изменился код, который готовит данные для расчёта и передаёт команды помпе. [APSManager.swift](Trio/Sources/APS/APSManager.swift) и [OpenAPS.swift](Trio/Sources/APS/OpenAPS/OpenAPS.swift) совпадают с локальной сборкой 51. Порядок сравнения и проверки описан в [инструкции по обновлению из Trio](DOCS/UPSTREAM_SYNC.md).

- **Локальная сборка 51** прошла 1 149 штатных проверок. Отдельный тест GS1 показал, что после выключения продления сохранённые показания всё ещё могут привести к отправке команд.
- **Сборка 50** проработала ночь на изолированном стенде с iPhone XR, физической помпой (Walnut) и симулятором глюкозы. За 7 ч 46 мин 58 с в фоне приложение завершило все 94 чтения по сигналам помпы. Две команды временного базала не исполнились. В этом прогоне не проверены ручное подтверждение болюса в iOS, ненулевая подача ровно в полночь, сборка 51 и реальные сенсоры.

## Авторы и лицензии

Спасибо участникам [nightscout/Trio](https://github.com/nightscout/Trio), Nightscout Foundation, Ivan Valkou и сообществам FreeAPS X, iAPS, [OpenAPS](https://github.com/openaps/oref0), [LoopKit](https://github.com/LoopKit), xDrip+, xDrip4iOS и JugglucoNG. Драйверы созданы сообществом. Названия моделей помогают найти нужный драйвер. Упоминание бренда не означает, что производитель одобрил интеграцию.

- Trio распространяется под [AGPL-3.0-or-later](LICENSE.txt). Сохранены [уведомления об авторских правах и сторонних компонентах](NOTICE.md) и [благодарности](ACKNOWLEDGEMENTS.md).
- [Walnut](https://github.com/d3xr/walnut) распространяется под AGPL-3.0-only. Перенесённый код драйверов xDrip — под GPL-3.0. Условия для отдельных компонентов приведены в [TrioPlusCGM/NOTICE.md](TrioPlusCGM/NOTICE.md).
- [Документация Trio](https://triodocs.org/) · [Документация OpenAPS](https://openaps.readthedocs.io/en/latest/) · [Как участвовать в разработке](CONTRIBUTING.md)
