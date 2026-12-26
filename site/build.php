<?php

/**
 * Builds the landing page, one folder per language, into dist/site.
 *
 *   php site/build.php
 *   php -S localhost:8000 -t dist/site
 *
 * Texts are in site/lang/*.json, the page itself is site/template.php.
 */

declare(strict_types=1);

const BASE_URL = 'https://mbpcoder.github.io/Branchi/';
const REPO_URL = 'https://github.com/mbpcoder/Branchi';

// The first language is served from the root.
const LANGUAGES = ['en', 'fa', 'ar', 'zh-CN', 'pt-BR', 'es', 'ja', 'ru'];

function e(string $text): string
{
    return htmlspecialchars($text, ENT_QUOTES);
}

/** Escapes the text and turns `code` into <code>. */
function rich(string $text): string
{
    return preg_replace('/`([^`]+)`/', '<code dir="ltr">$1</code>', e($text));
}

/** The text without the marks that rich() uses. */
function plain(string $text): string
{
    return str_replace('`', '', $text);
}

function path_of(string $code): string
{
    return $code === LANGUAGES[0] ? '' : "$code/";
}

function put(string $file, string $content): void
{
    if (! is_dir(dirname($file))) {
        mkdir(dirname($file), 0777, true);
    }
    if (file_put_contents($file, $content) === false) {
        throw new RuntimeException("Could not write $file");
    }
}

$root = dirname(__DIR__);
$out = "$root/dist/site";

$texts = [];
foreach (LANGUAGES as $code) {
    $texts[$code] = json_decode(file_get_contents(__DIR__ . "/lang/$code.json"), true, 512, JSON_THROW_ON_ERROR);

    // A text missing from one language should fail the build, not the page.
    $missing = array_diff_key($texts[LANGUAGES[0]], $texts[$code]);
    foreach (['rows', 'groups', 'questions'] as $key) {
        if (count($texts[$code][$key] ?? []) !== count($texts[LANGUAGES[0]][$key])) {
            $missing[$key] = true;
        }
    }
    foreach ($texts[LANGUAGES[0]]['groups'] as $i => $group) {
        if (count($texts[$code]['groups'][$i]['list'] ?? []) !== count($group['list'])) {
            $missing["groups[$i]"] = true;
        }
    }
    if ($missing) {
        throw new RuntimeException("$code.json: missing or incomplete: " . implode(', ', array_keys($missing)));
    }
}

$images = [];
foreach ($texts as $code => $t) {
    $base = $code === LANGUAGES[0] ? '' : '../';
    $hero = $t['hero_img'] ?? 'history';
    $images = [...$images, $hero, ...array_column($t['rows'], 'img')];

    ob_start();
    require __DIR__ . '/template.php';
    put("$out/" . path_of($code) . 'index.html', ob_get_clean());
}

foreach (array_unique($images) as $image) {
    put("$out/img/$image.png", file_get_contents("$root/docs/screenshots/$image.png"));
}

$assets = new RecursiveIteratorIterator(
    new RecursiveDirectoryIterator(__DIR__ . '/assets', FilesystemIterator::SKIP_DOTS)
);
foreach ($assets as $file) {
    put("$out/" . $assets->getSubPathname(), file_get_contents($file->getPathname()));
}

$urls = '';
$alternates = '';
foreach (LANGUAGES as $code) {
    $alternates .= '    <xhtml:link rel="alternate" hreflang="' . $code . '" href="' . BASE_URL . path_of($code) . "\"/>\n";
}
$alternates .= '    <xhtml:link rel="alternate" hreflang="x-default" href="' . BASE_URL . "\"/>\n";
foreach (LANGUAGES as $code) {
    $urls .= "  <url>\n    <loc>" . BASE_URL . path_of($code) . "</loc>\n$alternates  </url>\n";
}
put("$out/sitemap.xml", <<<XML
<?xml version="1.0" encoding="UTF-8"?>
<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9" xmlns:xhtml="http://www.w3.org/1999/xhtml">
$urls</urlset>

XML);

echo 'Built ' . count(LANGUAGES) . " languages in dist/site\n";
