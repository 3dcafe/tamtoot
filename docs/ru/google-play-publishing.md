# Публикация Google Play из GitHub Actions

Workflow `.github/workflows/publish-google-play.yml` запускается вручную: Actions → Publish Google Play production → Run workflow. Он собирает подписанный AAB и отправляет релиз сразу в production с `status: completed`, без внутреннего тестирования. Push сам публикацию не запускает. Локально ничего собирать не нужно.

## Внутреннее тестирование и ручной выпуск

1. В Play Console откройте «Внутреннее тестирование» → «Тестировщики», добавьте свой Google-аккаунт и сохраните список. Сервисному аккаунту из существующих секретов GitHub нужен доступ к выпуску в тестовых треках.
2. Запустите **Actions → Publish Google Play internal testing → Run workflow**. Если номер после `+` в `pubspec.yaml` уже занят, укажите в поле `version_code` новый номер выше всех ранее загруженных. Поле меняет только эту сборку. При пустом поле используется номер из проекта.
3. После загрузки откройте на устройстве ссылку для участия из Play Console под добавленным аккаунтом и установите приложение через Google Play. Номер проверяемой сборки указан в итогах GitHub Actions. Подписанный AAB доступен в артефактах как `tamtoot-google-play-internal-aab` в течение 14 дней.
4. После проверки создайте выпуск в Production в Play Console, выберите «Добавить из библиотеки» и укажите проверенный `versionCode`. Проверьте релиз и подтвердите отправку вручную. Не запускайте для этого повторную сборку через production workflow, поскольку Google Play уже принял этот номер.
5. Если нужны исправления, повторите внутреннее тестирование с новым номером. Учитывайте занятые тестами номера при следующем обновлении `pubspec.yaml`.

Подробнее в справке Google о [тестировщиках](https://support.google.com/googleplay/android-developer/answer/9845334?hl=ru) и [создании выпуска](https://support.google.com/googleplay/android-developer/answer/9859348?hl=ru).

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

Workflow прямой публикации в production читает `version` из `pubspec.yaml` выбранной ветки. Например, `0.1.10+10` даёт versionName `0.1.10` и versionCode `10`. Перед публикацией увеличьте число после `+` выше всех ранее загруженных versionCode. Workflow проверяет формат и диапазон 1–2100000000. Он не сверяется с историей Play и не увеличивает номер автоматически. Поля ручного ввода нет.

Google может отправить обновление на проверку. `completed` обозначает полный rollout после допуска к публикации, а не обход проверки. Если в Play Console включена Managed publishing, одобренные изменения могут ожидать ручной публикации. Отдельные состояния аккаунта/приложения могут требовать действий в консоли; workflow не меняет настройки аккаунта.

AAB сохраняется в artifacts как `tamtoot-google-play-aab` на 14 дней, даже если последующая отправка в Google завершится ошибкой. Workflow не запускает отдельные анализаторы или тесты.

Источники: [Google Play API setup](https://developers.google.com/android-publisher/getting_started), [upload-google-play action](https://github.com/r0adkll/upload-google-play).
