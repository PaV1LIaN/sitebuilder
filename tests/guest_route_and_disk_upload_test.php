<?php
// php tests/guest_route_and_disk_upload_test.php — no portal/database required.
namespace Bitrix\Main {
    final class EventManager
    {
        public static array $events = [];
        public static function getInstance(): self { return new self(); }
        public function addEventHandlerCompatible($module, $type, $callback, $file = false, $sort = 100): void
        {
            self::$events[$module][$type][$sort] = $callback;
        }
    }
}

namespace {
    if (PHP_SAPI !== 'cli') {
        http_response_code(404);
        exit;
    }

    function checkResult(bool $condition, string $label): void
    {
        if (!$condition) {
            throw new RuntimeException($label);
        }
    }

    final class Redirect extends RuntimeException {}
    function LocalRedirect(string $url): void { throw new Redirect($url); }

    $work = sys_get_temp_dir() . '/sb-guest-' . bin2hex(random_bytes(6));
    $prolog = '/bitrix/modules/main/include/prolog_before.php';
    mkdir(dirname($work . $prolog), 0700, true);
    mkdir($work . '/local/sitebuilder/config', 0700, true);
    file_put_contents($work . '/local/sitebuilder/config/auth.php', '<?php return [];');
    file_put_contents($work . $prolog, <<<'PHP'
<?php
$handlers = \Bitrix\Main\EventManager::$events['main']['OnBeforeProlog'] ?? [];
ksort($handlers);
foreach ($handlers as $handler) {
    $handler();
}
throw new RuntimeException('Bitrix file permission check');
PHP
    );

    try {
        $_SERVER['DOCUMENT_ROOT'] = $work;
        $uri = '/local/sitebuilder/s/baseknown/documents/?folder=3&src=share%2Fa';
        $_SERVER['REQUEST_URI'] = $uri;
        $GLOBALS['USER'] = new class {
            public bool $loggedIn = false;
            public function IsAuthorized(): bool { return $this->loggedIn; }
        };
        try {
            require __DIR__ . '/../router.php';
            throw new RuntimeException('No guest redirect');
        } catch (Redirect $redirect) {
            $url = $redirect->getMessage();
            parse_str(parse_url($url, PHP_URL_QUERY), $params);
            checkResult(parse_url($url, PHP_URL_PATH) === '/local/sitebuilder/login.php', 'Custom login form');
            checkResult($params['return'] === $uri, 'Original URL including query');
        }

        $GLOBALS['USER']->loggedIn = true;
        try {
            require $work . $prolog;
            throw new RuntimeException('File permissions skipped');
        } catch (RuntimeException $e) {
            checkResult($e->getMessage() === 'Bitrix file permission check', 'Session still reaches permissions');
        }
        checkResult(!defined('NOT_CHECK_PERMISSIONS'), 'Do not disable Bitrix permissions');
    } finally {
        unlink($work . $prolog);
        unlink($work . '/local/sitebuilder/config/auth.php');
        foreach (['/bitrix/modules/main/include', '/bitrix/modules/main', '/bitrix/modules', '/bitrix',
            '/local/sitebuilder/config', '/local/sitebuilder', '/local', ''] as $dir) {
            rmdir($work . $dir);
        }
    }

    require __DIR__ . '/../components/disk/lib/DiskSitebuilderBridge.php';
    require __DIR__ . '/../components/disk/lib/DiskNameSanitizer.php';
    require __DIR__ . '/../components/disk/lib/DiskUpload.php';

    $props = DiskSitebuilderBridge::normalizeDiskProps([
        'allowedExtensions' => ['.PNG,', '*.JPG;JPEG', 'zip .png'],
        'maxFileSize' => 50,
    ]);
    checkResult($props['allowedExtensions'] === ['png', 'jpg', 'jpeg', 'zip'], 'Mixed legacy formats');
    checkResult($props['maxFileSize'] === 50, 'Stored bytes are not silently multiplied');
    checkResult(DiskSitebuilderBridge::normalizeExtensions('pdf docx') === ['pdf', 'docx'], 'Documents only');
    checkResult(DiskSitebuilderBridge::normalizeExtensions([]) === [], 'No additional restrictions');
    $name = DiskNameSanitizer::sanitizeUploadName(str_repeat('фото', 40) . '.JPEG');
    checkResult(mb_strlen($name) === 100 && str_ends_with($name, '.JPEG'), 'Long UTF-8 filenames');
    checkResult(DiskNameSanitizer::sanitizeUploadName('Снимок_1_.jpg') === 'Снимок_1_.jpg', 'Preserve valid names');
    foreach ([UPLOAD_ERR_INI_SIZE => 'PHP_FILE_TOO_LARGE', UPLOAD_ERR_PARTIAL => 'UPLOAD_PARTIAL',
        UPLOAD_ERR_NO_TMP_DIR => 'UPLOAD_TMP_ERROR', UPLOAD_ERR_NO_FILE => 'NO_FILES'] as $errno => $expected) {
        try {
            DiskUpload::prepare(['name' => ['test.jpg'], 'error' => [$errno]], $props);
            throw new RuntimeException('Upload failure not detected');
        } catch (RuntimeException $e) {
            checkResult($e->getMessage() === $expected, $expected);
        }
    }
    echo "Guest route and Disk upload checks passed\n";
}
