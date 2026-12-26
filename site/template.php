<?php
/** @var string $code @var array $t @var array $texts @var string $base @var string $hero */
$releases = REPO_URL . '/releases';
$sentence = fn (string $text, string $file): string => strtr(e($text), [
    '{file}' => '<code dir="ltr">' . e($file) . '</code>',
    '{link}' => '<a href="' . $releases . '">' . e($t['releases']) . '</a>',
]);
$command = fn (string $lines): string => '<div class="cmd" dir="ltr"><pre><code>' . e($lines) . '</code></pre>'
    . '<button type="button" hidden data-done="' . e($t['copied']) . '">' . e($t['copy']) . '</button></div>';
$app = [
    '@context' => 'https://schema.org',
    '@type' => 'SoftwareApplication',
    'name' => 'Branchi',
    'description' => $t['description'],
    'url' => BASE_URL . path_of($code),
    'inLanguage' => $code,
    'applicationCategory' => 'DeveloperApplication',
    'operatingSystem' => 'Windows, macOS, Linux',
    'image' => BASE_URL . 'logo.svg',
    'screenshot' => BASE_URL . "img/$hero.png",
    'downloadUrl' => "$releases/latest",
    'license' => REPO_URL . '/blob/main/LICENSE',
    'sameAs' => REPO_URL,
    'isAccessibleForFree' => true,
    'offers' => ['@type' => 'Offer', 'price' => '0', 'priceCurrency' => 'USD'],
    'featureList' => array_map(plain(...), array_merge(...array_column($t['groups'], 'list'))),
];
$font = match ($code) {
    'fa', 'ar' => 'vazirmatn-arabic',
    'ru' => 'onest-cyrillic',
    default => 'onest-latin',
};
?>
<!DOCTYPE html>
<html lang="<?= $code ?>" dir="<?= $t['dir'] ?>">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title><?= e($t['title']) ?></title>
<meta name="description" content="<?= e($t['description']) ?>">
<link rel="canonical" href="<?= BASE_URL . path_of($code) ?>">
<?php foreach (LANGUAGES as $other): ?>
<link rel="alternate" hreflang="<?= $other ?>" href="<?= BASE_URL . path_of($other) ?>">
<?php endforeach ?>
<link rel="alternate" hreflang="x-default" href="<?= BASE_URL ?>">
<meta property="og:type" content="website">
<meta property="og:site_name" content="Branchi">
<meta property="og:locale" content="<?= $t['locale'] ?>">
<?php foreach ($texts as $other => $o): if ($other !== $code): ?>
<meta property="og:locale:alternate" content="<?= $o['locale'] ?>">
<?php endif; endforeach ?>
<meta property="og:title" content="<?= e($t['title']) ?>">
<meta property="og:description" content="<?= e($t['description']) ?>">
<meta property="og:url" content="<?= BASE_URL . path_of($code) ?>">
<meta property="og:image" content="<?= BASE_URL ?>img/<?= $hero ?>.png">
<meta property="og:image:width" content="1440">
<meta property="og:image:height" content="900">
<meta property="og:image:alt" content="<?= e($t['hero_alt']) ?>">
<meta name="twitter:card" content="summary_large_image">
<meta name="theme-color" content="#1457f5">
<link rel="icon" type="image/svg+xml" href="<?= $base ?>logo.svg">
<link rel="preload" as="font" type="font/woff2" href="<?= $base ?>fonts/<?= $font ?>-wght-normal.woff2" crossorigin>
<link rel="stylesheet" href="<?= $base ?>style.css">
<script type="application/ld+json"><?= json_encode($app, JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES | JSON_HEX_TAG | JSON_THROW_ON_ERROR) ?></script>
</head>
<body>
<div class="top">
  <header class="wrap">
    <a class="brand" href="./"><img src="<?= $base ?>logo.svg" width="36" height="36" alt="">Branchi</a>
    <nav>
      <a class="wide" href="#features"><?= e($t['features']) ?></a>
      <a class="wide" href="#install"><?= e($t['install']) ?></a>
      <a class="wide" href="#faq"><?= e($t['faq']) ?></a>
      <a href="<?= REPO_URL ?>">GitHub</a>
      <details class="lang">
        <summary aria-label="<?= e($t['language'] . ': ' . $t['name']) ?>"><?= e($t['name']) ?></summary>
        <ul>
<?php foreach ($texts as $other => $o): ?>
          <li><a lang="<?= $other ?>" hreflang="<?= $other ?>" dir="<?= $o['dir'] ?>" href="<?= ($base . path_of($other)) ?: './' ?>"<?= $other === $code ? ' aria-current="page"' : '' ?>><?= e($o['name']) ?></a></li>
<?php endforeach ?>
        </ul>
      </details>
    </nav>
  </header>
  <section class="hero wrap">
    <h1><?= e($t['headline']) ?></h1>
    <p><?= e($t['lead']) ?></p>
    <div class="actions">
      <a class="button" href="<?= $releases ?>/latest/download/branchi-setup.exe"><?= e($t['download']) ?></a>
      <a class="button ghost" href="#install"><?= e($t['others']) ?></a>
    </div>
  </section>
  <div class="stage">
    <svg class="graph" viewBox="0 0 1600 420" preserveAspectRatio="none" aria-hidden="true">
      <path d="M0 210H1600" stroke="#fff"/>
      <path d="M0 210H60C150 210 130 70 230 70H1370C1470 70 1450 210 1540 210H1600" stroke="#4fd8ff"/>
      <path d="M0 210H20C120 210 110 350 210 350H1390C1490 350 1480 210 1580 210H1600" stroke="#0b1f6b"/>
    </svg>
    <img class="shot" src="<?= $base ?>img/<?= $hero ?>.png" width="1440" height="900" fetchpriority="high" alt="<?= e($t['hero_alt']) ?>">
  </div>
</div>

<main>
  <section id="features" class="wrap rows" aria-label="<?= e($t['features']) ?>">
<?php foreach ($t['rows'] as $row): ?>
    <article>
      <div>
        <h2><?= e($row['title']) ?></h2>
        <p><?= rich($row['text']) ?></p>
      </div>
      <img class="shot" src="<?= $base ?>img/<?= $row['img'] ?>.png" width="1440" height="900" loading="lazy" alt="<?= e($row['alt']) ?>">
    </article>
<?php endforeach ?>
  </section>

  <section class="more">
    <div class="wrap">
      <h2><?= e($t['more']) ?></h2>
      <div class="groups">
<?php foreach ($t['groups'] as $group): ?>
        <section>
          <h3><?= e($group['title']) ?></h3>
          <ul>
<?php foreach ($group['list'] as $item): ?>
            <li><?= rich($item) ?></li>
<?php endforeach ?>
          </ul>
        </section>
<?php endforeach ?>
      </div>
    </div>
  </section>

  <section id="install" class="install">
    <div class="wrap">
      <h2><?= e($t['install_title']) ?></h2>
      <div class="systems">
        <div>
          <h3>Windows</h3>
          <?= $command("scoop bucket add branchi " . REPO_URL . "\nscoop install branchi") ?>

          <p><?= $sentence($t['or_download'], 'branchi-setup.exe') ?></p>
        </div>
        <div>
          <h3>macOS</h3>
          <?= $command("brew tap mbpcoder/branchi " . REPO_URL . "\nbrew install --cask branchi") ?>

          <p><?= e($t['mac_note']) ?></p>
          <?= $command('xattr -dr com.apple.quarantine /Applications/Branchi.app') ?>

        </div>
        <div>
          <h3>Linux</h3>
          <p><?= $sentence($t['linux_note'], '.snap') ?></p>
          <?= $command('sudo snap install --dangerous --classic ./branchi_*_amd64.snap') ?>

        </div>
      </div>
    </div>
  </section>

  <section id="faq" class="faq wrap">
    <h2><?= e($t['faq_title']) ?></h2>
    <div>
<?php foreach ($t['questions'] as $question): ?>
      <h3><?= e($question['q']) ?></h3>
      <p><?= rich($question['a']) ?></p>
<?php endforeach ?>
    </div>
  </section>
</main>

<footer class="wrap">
  <a class="brand" href="#"><img src="<?= $base ?>logo.svg" width="28" height="28" alt="">Branchi</a>
  <a href="<?= REPO_URL ?>">GitHub</a>
  <a href="<?= REPO_URL ?>#readme"><?= e($t['guide']) ?></a>
  <a href="<?= REPO_URL ?>/blob/main/LICENSE"><?= e($t['license']) ?></a>
</footer>
<script>
for (const button of document.querySelectorAll('.cmd button')) {
  if (!navigator.clipboard) break;
  button.hidden = false;
  const label = button.textContent;
  button.addEventListener('click', async () => {
    await navigator.clipboard.writeText(button.parentElement.querySelector('code').textContent);
    button.textContent = button.dataset.done;
    setTimeout(() => { button.textContent = label; }, 1600);
  });
}
const menu = document.querySelector('.lang');
document.addEventListener('click', (event) => { if (!menu.contains(event.target)) menu.open = false; });
document.addEventListener('keydown', (event) => { if (event.key === 'Escape') menu.open = false; });
</script>
</body>
</html>
