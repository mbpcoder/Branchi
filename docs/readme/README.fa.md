<div dir="rtl">

# Branchi — کلاینت گیت رایگان و متن‌باز برای ویندوز، مک و لینوکس

<p align="center">
  <a href="../../README.md">English</a> ·
  <b>فارسی</b> ·
  <a href="README.ar.md">العربية</a> ·
  <a href="README.zh-CN.md">简体中文</a> ·
  <a href="README.pt-BR.md">Português (Brasil)</a> ·
  <a href="README.es.md">Español</a> ·
  <a href="README.ja.md">日本語</a> ·
  <a href="README.ru.md">Русский</a>
</p>

<p align="center">
  <img src="../branchi-demo.gif" width="820" alt="معرفی کلاینت گیت Branchi" />
</p>

**Branchi** یک کلاینت گیت دسکتاپ، رایگان و متن‌باز (MIT) برای ویندوز، macOS و لینوکس است؛ با هسته‌ای به زبان **Rust** و رابط کاربری **Flutter**. کارهای روزمره گیت را انجام می‌دهد و امکاناتی دارد که در بیشتر نرم‌افزارهای گیت نیست: **به‌روزرسانی همه مخزن‌های یک پوشه با یک کلیک**، **گزارش فعالیت مخزن و هر نویسنده**، **ترمینال داخلی** و پشتیبانی کامل از **زبان فارسی، راست‌چین و تقویم شمسی**.

اگر دنبال یک نرم‌افزار گیت با محیط فارسی یا جایگزینی برای Fork، Sourcetree، GitHub Desktop، GitKraken یا TortoiseGit هستید، Branchi را امتحان کنید.

رابط کاربری Branchi به فارسی، انگلیسی، عربی، چینی ساده‌شده، پرتغالی برزیل، اسپانیایی، ژاپنی و روسی در دسترس است.

## امکانات

- تاریخچه کامیت‌ها همراه با شاخه‌ها، جست‌وجوی کامیت و نمایش تغییرات فایل به فایل
- گروه‌بندی شاخه‌ها در پوشه‌ها (مثل `feature/` و `hotfix/`)؛ ادغام (merge)، ری‌بیس، ساخت و حذف شاخه با کلیک راست
- انتخاب دقیق فایل‌ها برای کامیت، یا کامیت و پوش در یک مرحله
- استش‌ها و ورک‌تری‌ها برای کار هم‌زمان روی چند شاخه
- دریافت (fetch)، پول و پوش؛ پول فقط به‌صورت fast-forward است و تغییرات کامیت‌نشده را بازنویسی نمی‌کند
- پول خودکار شاخه جاری طبق زمان‌بندی
- به‌روزرسانی امن همه مخزن‌های یک پوشه با هم
- گزارش فعالیت برای کل مخزن و هر نویسنده، با بازه زمانی دلخواه
- باز کردن چند مخزن در تب‌های جداگانه
- ویرایشگر کد و ترمینال داخلی
- پشتیبانی از پروکسی HTTP، HTTPS و SOCKS5 برای همه مخزن‌ها یا هر مخزن
- چیدمان کامل راست‌چین، تقویم شمسی (جلالی) و میلادی، و پوسته روشن و تیره
- برای کارهای روزمره نیازی به نصب جداگانه گیت نیست

## تصاویر

<p>
  <img src="../screenshots/report-persian.png" width="400" alt="Branchi به زبان فارسی با تقویم شمسی" />
  <img src="../screenshots/history.png" width="400" alt="تاریخچه کامیت‌ها" />
</p>
<p>
  <img src="../screenshots/changes.png" width="400" alt="تغییرات و کامیت" />
  <img src="../screenshots/folder-update.png" width="400" alt="به‌روزرسانی همه مخزن‌های یک پوشه" />
</p>
<p>
  <img src="../screenshots/report.png" width="400" alt="گزارش فعالیت مخزن" />
  <img src="../screenshots/worktrees.png" width="400" alt="ورک‌تری‌ها و تغییر شاخه" />
</p>

## نصب

### Windows (Scoop)

<div dir="ltr">

```powershell
scoop bucket add branchi https://github.com/mbpcoder/Branchi
scoop install branchi
```

</div>

یا فایل `branchi-setup.exe` را از [آخرین نسخه](https://github.com/mbpcoder/Branchi/releases/latest) دانلود کنید.

### Linux (Snap)

<div dir="ltr">

```bash
sudo snap install branchi --classic
```

</div>

### macOS (Homebrew)

<div dir="ltr">

```bash
brew tap mbpcoder/branchi https://github.com/mbpcoder/Branchi
brew install --cask branchi
```

</div>

Branchi هنوز با Apple Developer ID امضا نشده است؛ برای مجاز کردن اولین اجرا این دستور را بزنید:

<div dir="ltr">

```bash
xattr -dr com.apple.quarantine /Applications/Branchi.app
```

</div>

یا فایل `branchi-macos.dmg` را از [آخرین نسخه](https://github.com/mbpcoder/Branchi/releases/latest) دانلود کنید.

## اطلاعات بیشتر

راهنمای کامل امکانات، ساخت از سورس، امضای کد و حریم خصوصی در [README انگلیسی](../../README.md) آمده است.

## مجوز

Branchi تحت [مجوز MIT](../../LICENSE) منتشر شده است.

</div>
