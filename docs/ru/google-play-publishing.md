# Публикация Google Play из GitHub Actions

Workflow `.github/workflows/publish-google-play.yml` запускается вручную: Actions → Publish Google Play production → Run workflow. Он собирает подписанный AAB и отправляет релиз сразу в production с `status: completed`, без внутреннего тестирования. Push сам публикацию не запускает. Локально ничего собирать не нужно.

## Внутреннее тестирование и ручной выпуск

1. В Play Console откройте «Внутреннее тестирование» → «Тестировщики», добавьте свой Google-аккаунт и сохраните список. Сервисному аккаунту из существующих секретов GitHub нужен доступ к выпуску в тестовых треках.
2. Запустите **Actions → Publish Google Play internal testing → Run workflow**. Оставьте поле `version_code` пустым для автоматического выбора номера. По умолчанию флажок `test_label` включён, и на верхней панели появится `TEST` рядом с версией. Если планируете перенести тот же AAB в Production, снимите флажок **до сборки**. Метка встроена в приложение и сохранится при переносе.
3. После загрузки откройте на устройстве ссылку для участия из Play Console под добавленным аккаунтом и установите приложение через Google Play. Номер проверяемой сборки указан в итогах GitHub Actions. Подписанный AAB доступен в артефактах как `tamtoot-google-play-internal-aab` в течение 14 дней.
4. После проверки создайте выпуск в Production в Play Console, выберите «Добавить из библиотеки» и укажите проверенный `versionCode`. Проверьте релиз и подтвердите отправку вручную. Не запускайте для этого повторную сборку через production workflow, поскольку Google Play уже принял этот номер.
5. Для следующего теста запустите workflow заново. После успешной загрузки он учтёт занятый номер.

## Автоматический номер сборки

Оба workflow запускают `tool/google_play_version.rb` до сборки и используют одну группу параллельности. Версия для пользователей берётся из части перед `+` в `pubspec.yaml`. Число после `+` задаёт нижнюю границу для Android. Скрипт запрашивает текущие AAB, APK и релизы всех треков, прибавляет единицу к максимальному коду и выбирает большее из результата и нижней границы. Например, при `0.1.16+16` и максимальном коде 16 получится `0.1.16+17`. Файл проекта не изменяется.

Библиотека Google Auth получает OAuth-токен напрямую по ключу из существующего секрета `GOOGLE_PLAY_SERVICE_ACCOUNT_JSON`. Для этого шага не требуется IAM Service Account Credentials API. Скрипт открывает временную правку Google Play и удаляет её без публикации. При ошибке API сборка останавливается. Номер рассчитывается заново при каждом запуске и не резервируется до загрузки. Избегайте одновременных ручных загрузок. Если ранее использованный код отсутствует в текущих данных API, укажите больший свободный `version_code` для внутреннего теста или повысьте нижнюю границу в `pubspec.yaml`. Максимальный код — 2100000000.


## Secrets

GitHub → Settings → Secrets and variables → Actions → New repository secret:

| Имя | Значение |
| --- | --- |
| `ANDROID_KEYSTORE_BASE64` | Base64 содержимого keystore с upload key, принятым Google Play для этого приложения |
| `ANDROID_KEYSTORE_PASSWORD` | Пароль keystore |
| `ANDROID_KEY_ALIAS` | Alias upload key внутри keystore |
| `ANDROID_KEY_PASSWORD` | Пароль этого ключа |
| `GOOGLE_PLAY_SERVICE_ACCOUNT_JSON` | Полное содержимое JSON-ключа сервисного аккаунта, без Base64 |

Первые четыре secrets совпадают с используемыми в существующей сборке AAB: если там нужный Google Play upload key, повторно добавлять их не требуется. На macOS Base64 можно скопировать в буфер командой `base64 -i /absolute/path/to/upload-keystore.jks | tr -d '\n' | pbcopy`. Ключи не добавляются в репозиторий.

## Доступ Google

В Google Cloud включите Google Play Android Developer API, создайте сервисный аккаунт и его JSON-ключ. Email из `client_email` пригласите в Play Console → Users and permissions, предоставьте доступ к Tamtoot и разрешение выпуска в production. JSON вставьте в соответствующий secret. Package name workflow: `dev.tamtoot.tamtoot`; он должен совпадать с уже опубликованным приложением.

Google может отправить обновление на проверку. `completed` обозначает полный rollout после допуска к публикации, а не обход проверки. Если в Play Console включена Managed publishing, одобренные изменения могут ожидать ручной публикации. Отдельные состояния аккаунта/приложения могут требовать действий в консоли; workflow не меняет настройки аккаунта.

AAB сохраняется в artifacts как `tamtoot-google-play-aab` на 14 дней, даже если последующая отправка в Google завершится ошибкой. Workflow не запускает отдельные анализаторы или тесты.

Источники: [Google Play API setup](https://developers.google.com/android-publisher/getting_started), [upload-google-play action](https://github.com/r0adkll/upload-google-play).
