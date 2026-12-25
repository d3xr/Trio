# TrioPlusCGM

Прямое чтение CGM внутри Trio+ без второго приложения. Драйверы перенесены из сборки владельца
[d3xr/xdrip-plus](https://github.com/d3xr/xdrip-plus) `custom-build` `be10b6a` (xDrip4iOS 7.2.1).
Происхождение каждого файла — `PROVENANCE.json`, лицензии — `NOTICE.md`.

**Статус: экспериментально.** Источники скрыты, пока в настройках CGM не включён переключатель
«Experimental Trio++ CGM sources». Автоматическая подача (временный базал, SMB) не выполняется,
пока активен источник Trio++ и 60 минут после его последнего показания. Расчёт решения не меняется.

## Модули

| Каталог | Что внутри | Сборка |
| --- | --- | --- |
| `Sources/TrioPlusCGMCore` | Модели датчиков и матрица возможностей, сеанс (запрос / подтверждение / факт), фильтр показаний, супервизор связи, блокировка автоподачи, флаг | SwiftPM, без зависимостей |
| `Sources/XDripDrivers/Vendor` | Драйверы xDrip+ почти дословно: Ottai, Sibionics GS1, AiDex, базовый BluetoothTransmitter | SwiftPM |
| `Sources/XDripDrivers/Compat` | Замена частей приложения xDrip, политика Trio++ (`TrioPlusDriverPolicy`), заглушка GS1Native | SwiftPM |
| `Sources/XDripDrivers/Bridge` | Мост драйвер → события, `SourceController` (весь путь хоста без LoopKit), вход в аккаунт Ottai, поиск GS1 | SwiftPM |
| `Adapter` | LoopKit `CGMManagerUI` (три семейства) и SwiftUI | В таргете Trio, только Xcode |
| `LinuxShims` | CoreBluetooth (с симуляцией GATT), CommonCrypto, Security, os, CryptoKit — только для тестов на Linux | Только Linux |

## Возможности

| | Ottai Global M8 | Ottai CN | Sibionics GS1 CN | AiDex/LinX/LumiFlex |
| --- | --- | --- | --- | --- |
| Чтение | проверено владельцем в xDrip+ | не проверено | проверено владельцем (уже работающий датчик) | не проверено |
| История после обрыва | не проверено | не проверено | не проверено | не проверено |
| Запуск нового | не проверено в Trio++ (в xDrip+ проверено с запросом 30 дней) | не проверено, нужен NFC — не входит | отдельной команды нет; первый Connect может запустить | не проверено |
| Прогрев | 60 мин | 60 мин | 60 мин | 60 мин (по инструкции) |
| Срок | от облака, не более 15 д | то же | 14 д | сообщает датчик |
| Продление | не предлагается | не предлагается | не предлагается | нет у производителя |

Нужен аккаунт производителя: Ottai (ключи Bluetooth по сенсору). GS1 требует GS1Native
(`scripts/fetch-gs1native.sh`, бинарник в Git не хранится); без него глюкоза GS1 не публикуется.

## Проверка

```sh
swift test                              # Linux или macOS
sh scripts/mac-verify.sh                # macOS + Xcode: тесты и сборка пакета для iOS Simulator
python3 -I scripts/check_provenance.py  # дословность импорта и объявленные патчи
```
