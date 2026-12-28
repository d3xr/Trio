# TrioPlusCGM — происхождение и лицензии

Модуль добавляет в Trio+ прямое чтение CGM, ранее реализованное во форке xDrip4iOS владельца.

| Часть | Источник | Лицензия |
| --- | --- | --- |
| `Sources/XDripDrivers/Vendor/**` | [d3xr/xdrip-plus](https://github.com/d3xr/xdrip-plus) ветка `custom-build`, коммит `be10b6a1719d5006fe05dd70487a89165ae44aa7`. Файлы и SHA-256 исходной копии — в `PROVENANCE.json`. Исходные и итоговые контрольные суммы и причины правок указаны в PROVENANCE.json. | GPL-3.0 ([xDrip4iOS](Licenses/xDrip4iOS-GPL-3.0.txt)) |
| Ottai/Syai (`Vendor/Ottai`) | Сообщество: xdripswift PR #736 (донор `d0e212af`), порт JugglucoNG (`ctqvva/JugglucoNG` `11e6e29`, `91fed63`), доработки владельца | GPL-3.0-or-later |
| Sibionics GS1 CN (`Vendor/Sibionics`) | Порт протокола JugglucoNG `11e6e29` (SibionicsProtocol.kt/SibionicsConstants.kt), доработки владельца. Вычислительное ядро GS1Native — отдельный бинарник, в Git не входит (см. `scripts/fetch-gs1native.sh`, `Vendor/GS1Native/NOTICE.md` в xdrip-plus). | GPL-3.0-or-later |
| AiDex/LinX/LumiFlex (`Vendor/Aidex`) | xdripswift PR #740, доработки владельца | GPL-3.0 |
| Базовые классы (`Vendor/Generic`) | xDrip4iOS (Johan Degraeve и участники) | GPL-3.0 |
| `Sources/TrioPlusCGMCore`, `Sources/XDripDrivers/Compat`, `Adapter/`, тесты | Новый код Trio++ | AGPL-3.0, как Trio |

Trio распространяется по AGPL-3.0; раздел 13 GPL-3.0/AGPL-3.0 разрешает объединение с кодом GPL-3.0.
Алгоритм GS1 и облачные протоколы Ottai — результат обратной разработки сообщества, не официальные SDK производителей.
