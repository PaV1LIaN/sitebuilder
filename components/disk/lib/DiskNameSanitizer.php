<?php

class DiskNameSanitizer
{
    public static function sanitizeUploadName(string $name): string
    {
        $name = trim($name);
        $extension = pathinfo($name, PATHINFO_EXTENSION);
        $safe = self::sanitizeFolderName($name, 'file');
        if ($extension === '' || (mb_strlen($name) <= 100 && pathinfo($safe, PATHINFO_EXTENSION) === $extension)) {
            return $safe;
        }

        // Лимит адаптера — 100 символов. Сокращаем только основу имени.
        $base = self::sanitizeFolderName(pathinfo($name, PATHINFO_FILENAME), 'file');
        $length = 99 - mb_strlen($extension);
        if ($length < 1 || self::sanitizeFolderName($extension, '') !== $extension) {
            throw new RuntimeException('INVALID_UPLOAD_NAME');
        }
        return rtrim(mb_substr($base, 0, $length), " .-_") . '.' . $extension;
    }

    public static function sanitizeFolderName(string $name, string $fallback = 'Новая папка'): string
    {
        $name = trim($name);

        // Убираем явно проблемные символы для Disk / файловых имен
        $name = preg_replace('/[\\\\\\/\\:\\*\\?"<>\\|]+/u', ' ', $name);

        // Схлопываем пробелы
        $name = preg_replace('/\\s+/u', ' ', $name);

        $name = trim($name, " \t\n\r\0\x0B.-_");

        if ($name === '') {
            $name = $fallback;
        }

        // Ограничим длину
        if (mb_strlen($name) > 100) {
            $name = mb_substr($name, 0, 100);
            $name = rtrim($name, " \t\n\r\0\x0B.-_");
        }

        if ($name === '') {
            $name = $fallback;
        }

        return $name;
    }
}
