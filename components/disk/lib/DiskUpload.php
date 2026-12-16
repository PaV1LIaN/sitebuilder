<?php

final class DiskUpload
{
    /** Если PHP отбросил всё тело запроса, нет даже поля sessid. */
    public static function checkRequestSize(): void
    {
        if ($_POST || $_FILES) {
            return;
        }
        $limit = trim((string)ini_get('post_max_size'));
        $bytes = (int)$limit;
        $bytes *= match (strtolower(substr($limit, -1))) {
            'g' => 1073741824,
            'm' => 1048576,
            'k' => 1024,
            default => 1,
        };
        if ($bytes > 0 && (int)($_SERVER['CONTENT_LENGTH'] ?? 0) > $bytes) {
            throw new RuntimeException('POST_TOO_LARGE');
        }
    }

    /** Проверяем весь запрос до первого обращения к uploadFile. */
    public static function prepare(array $files, array $settings): array
    {
        if (empty($files['name']) || !is_array($files['name'])) {
            throw new RuntimeException('NO_FILES');
        }
        $allowed = $settings['allowedExtensions'] ?? [];
        $limit = (int)($settings['maxFileSize'] ?? 0);
        $prepared = [];
        foreach ($files['name'] as $i => $name) {
            $error = $files['error'][$i] ?? UPLOAD_ERR_NO_FILE;
            if ($error !== UPLOAD_ERR_OK) {
                throw new RuntimeException(match ($error) {
                    UPLOAD_ERR_INI_SIZE, UPLOAD_ERR_FORM_SIZE => 'PHP_FILE_TOO_LARGE',
                    UPLOAD_ERR_PARTIAL => 'UPLOAD_PARTIAL',
                    UPLOAD_ERR_NO_FILE => 'NO_FILES',
                    UPLOAD_ERR_NO_TMP_DIR, UPLOAD_ERR_CANT_WRITE => 'UPLOAD_TMP_ERROR',
                    UPLOAD_ERR_EXTENSION => 'UPLOAD_STOPPED',
                    default => 'UPLOAD_ERROR',
                });
            }

            $tmp = $files['tmp_name'][$i] ?? null;
            if (!is_string($name) || !is_string($tmp) || !is_uploaded_file($tmp)) {
                throw new RuntimeException('UPLOAD_ERROR');
            }
            $size = (int)filesize($tmp);
            if ($limit > 0 && $size > $limit) {
                throw new RuntimeException('FILE_TOO_LARGE');
            }

            $name = DiskNameSanitizer::sanitizeUploadName($name);
            $ext = mb_strtolower(pathinfo($name, PATHINFO_EXTENSION));
            if ($allowed && !in_array($ext, $allowed, true)) {
                throw new RuntimeException('EXTENSION_NOT_ALLOWED');
            }

            // При перетаскивании браузер может отправить application/octet-stream.
            $type = (string)($files['type'][$i] ?? '');
            $expected = match ($ext) {
                'jpg', 'jpeg', 'jfif' => 'image/jpeg',
                'png' => 'image/png',
                'gif' => 'image/gif',
                'webp' => 'image/webp',
                default => null,
            };
            if ($expected !== null) {
                $image = @getimagesize($tmp);
                if (($image['mime'] ?? '') !== $expected) {
                    throw new RuntimeException('IMAGE_FORMAT_MISMATCH');
                }
                $type = $expected;
            }

            $prepared[] = [
                'name' => $name,
                'type' => $type,
                'tmp_name' => $tmp,
                'error' => UPLOAD_ERR_OK,
                'size' => $size,
            ];
        }
        return $prepared;
    }

    /** В браузер передаём только известные сообщения, а не исключения Битрикса. */
    public static function reportError(Throwable $error, array $settings): void
    {
        $code = $error->getMessage();
        if (str_starts_with($code, 'DISK_UPLOAD_FILE_ERROR')) {
            $code = 'DISK_UPLOAD_FILE_ERROR';
        }
        $message = match ($code) {
            'BAD_SESSID', 'EMPTY_SESSID', 'NOT_AUTHORIZED' => 'Сессия устарела. Обновите страницу и войдите снова.',
            'ACCESS_DENIED' => 'Нет прав на загрузку в эту папку. Обратитесь к владельцу сайта.',
            'FOLDER_OUT_OF_SCOPE', 'DISK_FOLDER_NOT_FOUND', 'INVALID_FOLDER_ID', 'ROOT_FOLDER_NOT_RESOLVED'
                => 'Папка недоступна. Обновите страницу и откройте нужную папку.',
            'NO_FILES' => 'Сервер не получил файл. Выберите его заново.',
            'POST_TOO_LARGE' => 'Превышен лимит запроса на сервере (' . ini_get('post_max_size') . '). Выберите файл меньшего размера.',
            'PHP_FILE_TOO_LARGE' => 'Файл превышает лимит загрузки на сервере (' . ini_get('upload_max_filesize') . ').',
            'FILE_TOO_LARGE' => 'Превышен лимит блока «Диск»: ' . self::sizeLabel((int)($settings['maxFileSize'] ?? 0)) . ' на файл.',
            'EXTENSION_NOT_ALLOWED' => 'Расширение не разрешено в этом блоке. Разрешены: ' . implode(', ', $settings['allowedExtensions'] ?? []) . '.',
            'INVALID_UPLOAD_NAME' => 'Проверьте имя и расширение файла.',
            'IMAGE_FORMAT_MISMATCH' => 'Изображение повреждено или формат не совпадает с расширением. Сохраните его заново в нужном формате.',
            'UPLOAD_PARTIAL' => 'Файл передан не полностью. Повторите загрузку.',
            'UPLOAD_TMP_ERROR' => 'Сервер не смог записать временный файл. Сообщите администратору.',
            'UPLOAD_STOPPED' => 'Сервер остановил загрузку. Обратитесь к администратору.',
            'UPLOAD_ERROR' => 'Не удалось прочитать загруженный файл. Попробуйте ещё раз.',
            'DISK_UPLOAD_FILE_ERROR' => 'Битрикс.Диск не сохранил файл. Проверьте, нет ли файла с таким именем, или сообщите администратору.',
            default => null,
        };
        if ($message === null) {
            return;
        }
        http_response_code(match ($code) {
            'BAD_SESSID', 'EMPTY_SESSID', 'NOT_AUTHORIZED', 'ACCESS_DENIED', 'FOLDER_OUT_OF_SCOPE' => 403,
            'POST_TOO_LARGE', 'PHP_FILE_TOO_LARGE', 'FILE_TOO_LARGE' => 413,
            'UPLOAD_TMP_ERROR', 'DISK_UPLOAD_FILE_ERROR' => 500,
            default => 422,
        });
        DiskResponse::error($code, $message);
    }

    private static function sizeLabel(int $bytes): string
    {
        return $bytes < 1048576 ? $bytes . ' Б' : round($bytes / 1048576, 2) . ' МБ';
    }
}
