<?php

DiskUpload::checkRequestSize();
DiskCsrf::validateFromRequest();

$currentUserId = DiskCurrentUser::requireId();

$context = DiskContextFactory::fromArray([
    'siteId' => (int)($_POST['siteId'] ?? 0),
    'pageId' => (int)($_POST['pageId'] ?? 0),
    'blockId' => (int)($_POST['blockId'] ?? 0),
    'currentUserId' => $currentUserId,
]);

DiskValidator::assertContext($context);

$settings = DiskSettingsRepository::ensureExistsForBlock(
    $context->blockId,
    $context->siteId,
    $context->pageId,
    $context->currentUserId
);

$rootFolderId = DiskRootResolver::resolve($context, $settings);
$currentFolderId = (int)($_POST['currentFolderId'] ?? 0);
DiskValidator::assertFolderInsideRoot($currentFolderId, $rootFolderId, $context);
$permissions = DiskValidator::assertCanForFolder(
    $context,
    $settings,
    $currentFolderId,
    (int)$rootFolderId,
    'canUpload'
);
DiskValidator::assertCan($permissions, 'canView');

sb_disk_release_session_lock();

$normalizedFiles = DiskUpload::prepare($_FILES['files'] ?? [], $settings);

$adapter = new DiskBitrixStorageAdapter($context->currentUserId);
$result = $adapter->uploadFiles($context, $currentFolderId, $normalizedFiles, $settings);

DiskResponse::success([
    'uploadResult' => $result,
]);
