[🇺🇸 English](#english) | [🇷🇺 Русский](#русский)

# Updating Trio+ from upstream · Обновление из Trio

## English

**Installing an update?** Use the reviewed `main` of [d3xr/Trio](https://github.com/d3xr/Trio) and the [Browser Build guide](../fastlane/testflight.md). The following procedure is for maintainers. A generic **Sync fork** button can select stock Trio in the same GitHub fork network. Check the source and target before merging. Browser Build never syncs source code.

### Where the fork starts

The official [v1.1.0 tag](https://github.com/nightscout/Trio/tree/v1.1.0) points to `3491b2b12894cabc5701f9b036be00e25c685485`. The fork adds `Vendor/Walnut`, `TrioPlusCGM`, the device catalog, interfaces for pump history and glucose, storage migrations, tests and build wiring. There are 36 changed files under `Trio/Sources` relative to the tag. A three-way merge keeps that history reviewable without rewriting a public branch.

The calculation files in `trio-oref`, `AlgorithmPackage` and `Trio/Sources/APS/OpenAPSSwift` match the Frosty tag. The host wrappers in `APSManager.swift` and `OpenAPS/OpenAPS.swift` include Trio+ integration changes. Keep the reviewed wrappers, their dosing-mode checks and the Core Data models under independent review.

### Prepare a disposable branch

Run the following from a clean full clone. Replace the illustrative `v1.2.0` with a published, verified upstream tag. Compare its resolved commit against the upstream release page. For signed tags, verify the signature against the trusted maintainer key as well.

```sh
export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
git status --short
git remote -v
git remote add upstream https://github.com/nightscout/Trio.git
git remote get-url upstream
git fetch --no-tags upstream refs/tags/v1.1.0:refs/tags/v1.1.0
git rev-parse 'v1.1.0^{commit}'
next=v1.2.0
git fetch --no-tags upstream "refs/tags/$next:refs/tags/$next"
git rev-parse "$next^{commit}"
git diff --stat v1.1.0 "$next" -- .gitmodules Trio/Sources/APS Model trio-oref AlgorithmPackage
git merge-base --is-ancestor v1.1.0 main &&
  git switch -c "review/trio-$next" main &&
  git merge --no-ff --no-commit "$next"
```

If `upstream` exists, skip the add command and check its URL. Stop on any unexpected revision. Review the conflict list with `git diff --name-only --diff-filter=U`. Never resolve the entire APS, storage or project file by choosing one side wholesale. Use `git merge --abort` before committing to leave the trial.

### Reconcile and check

1. Inspect upstream changes to every pinned dependency. Keep the Walnut gitlink at a reviewed, publicly reachable commit. Check `.gitmodules` for exactly the expected HTTPS URLs before running submodule commands. Check schemes, build phases, app groups, signing, Watch and Live Activity targets, and all Browser Build jobs.
2. Compare the three calculation paths to the **new** tag. Investigate every unexpected change. Review therapy data, journal identities, migrations and consent checks separately. Keep the GS1 binary outside Git. If the source pin changes, independently verify all files and notices before accepting new SHA-256 values.
3. Review any change to [the baseline](../scripts/trio-plus.lock.json), including changes to the validator itself. A reviewed update must set the new upstream commit, check all gitlinks and explicitly update only approved file hashes. Use `shasum -a 256 path/to/file` for a regular file. For a symbolic link hash the target string with no trailing newline. Never regenerate the baseline from an unreviewed tree to make a failure disappear. A change to the protected path set needs review of [the validator](../TrioPlusCGM/scripts/check_host_boundaries.py).
4. Stage only reviewed files and finish the **local** merge. The verifier compares HEAD, the index, disk contents and the lock. A partially resolved merge is expected to fail.

```sh
git diff --cached --stat
git diff --cached --check
git commit
git submodule sync --recursive
git submodule update --init --recursive
git diff --exit-code "$next" HEAD -- trio-oref AlgorithmPackage Trio/Sources/APS/OpenAPSSwift
./TrioPlusCGM/scripts/fetch-gs1native.sh
./scripts/verify-trio-plus.sh
```

**One-command check** — `./scripts/verify-trio-plus.sh` checks the protected source and build files, dependency revisions, Walnut checkout, driver provenance and the installed GS1Native lock. It does not sign, install or submit an app. A new clone needs the recursive checkout and the download command first. If a changed lock rejects an older GS1 installation, perform the trial in a fresh clone.

### Acceptance before merging

Run the [Walnut tests](https://github.com/d3xr/walnut#build-and-test), hosted [CGM checks](../TrioPlusCGM/README.md), Trio Tests, an unsigned Release build and the signed Browser Build on the reviewed fork. Inspect the archive and do an isolated-device update with a backup. Check pump state recovery, midnight, delayed command responses, manual authentication and background BLE. Check each physical sensor and verify that opting out of GS1 extended readings stops new readings while retaining history. Never use a person as a test environment.

If acceptance fails, retain the previous main, tag and dependency pins. After a published merge, use a reviewed revert on a fresh branch. A code revert is not a data migration. Verify any restoration plan on an isolated device first.

## Русский

**Для обычного обновления** выберите проверенную `main` из [d3xr/Trio](https://github.com/d3xr/Trio) и следуйте [инструкции](../README.ru.md#browser-build). Кнопка **Sync fork** в общей сети форков может предложить исходный Trio. Проверьте владельца и ветку. Browser Build сам код не обновляет.

### Границы изменений

Основа — официальный тег `v1.1.0` с коммитом `3491b2b12894cabc5701f9b036be00e25c685485`. Помимо `Vendor/Walnut` и `TrioPlusCGM`, изменены 36 файлов в `Trio/Sources`, модели данных, тесты и настройки сборки. Файлы вычислений `trio-oref`, `AlgorithmPackage` и `OpenAPSSwift` совпадают с тегом. В `APSManager.swift` и `OpenAPS/OpenAPS.swift` есть изменения для взаимодействия с устройствами и проверки режима контура. Их нужно проверять отдельно.

1. В чистом полном клоне выполните [первый блок команд](#prepare-a-disposable-branch). В примере `v1.2.0` — условный будущий тег. Сначала убедитесь, что он опубликован, и сверьте хеш с источником. Для подписанного тега проверьте подпись доверенным ключом. Если `upstream` уже настроен, пропустите добавление и проверьте адрес.
2. Работайте в отдельной ветке. Команда `git merge --no-ff --no-commit` оставит изменения для просмотра. Список конфликтов покажет `git diff --name-only --diff-filter=U`. Разбирайте конфликты в APS, хранилище и проекте Xcode по отдельности. До коммита пробное слияние можно отменить через `git merge --abort`.
3. Сверьте адреса и закреплённые версии сабмодулей, доступность Walnut без авторизации, проект Xcode, группы приложения, Watch, Live Activity и все задания Browser Build. Проверьте миграции, идентификаторы журнала, согласие на продление и обработку неопределённых команд. Если меняется GS1Native, отдельно сверьте источник, все файлы и лицензии. Бинарный пакет в Git не добавляйте.
4. Изменения в [контрольном списке](../scripts/trio-plus.lock.json) и [проверяющем скрипте](../TrioPlusCGM/scripts/check_host_boundaries.py) должен посмотреть второй разработчик. Обновляйте только подтверждённые значения. Для обычного файла используйте `shasum -a 256 путь`, для символьной ссылки считайте хеш текста назначения без перевода строки. Простая перезапись всех хешей скроет нежелательные изменения.
5. Добавьте в индекс только проверенные файлы и выполните [второй блок](#reconcile-and-check). На этапе локального коммита сверьте расчётные файлы с новым тегом. Если старый GS1Native не проходит новую проверку, используйте свежий клон.

**Одна команда для повторной проверки** — `./scripts/verify-trio-plus.sh`. Она сравнивает защищённые файлы с коммитом и индексом, проверяет 18 сабмодулей, происхождение драйверов и SHA-256 GS1Native. На новом клоне сначала инициализируйте сабмодули и загрузите GS1Native. Проверка не запускает сборку и не обращается к телефону.

До слияния нужны тесты Walnut, CGM и Trio, Release, подписанный Browser Build и обновление на изолированном телефоне после резервирования. Проверьте полночь, восстановление помпы, ручную авторизацию, задержки ответов, фоновые сигналы и каждый живой сенсор. После выключения продления GS1 история сохраняется, поступление новых продлённых показаний должно прекратиться. При сбое оставьте прежнюю версию. После публикации отменяйте изменения отдельным проверенным коммитом. Возврат кода сам по себе не откатывает базу данных.
