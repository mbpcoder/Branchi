<div dir="rtl">

# Branchi — عميل Git مجاني ومفتوح المصدر لأنظمة ويندوز وماك ولينكس

<p align="center">
  <a href="../../README.md">English</a> ·
  <a href="README.fa.md">فارسی</a> ·
  <b>العربية</b> ·
  <a href="README.zh-CN.md">简体中文</a> ·
  <a href="README.pt-BR.md">Português (Brasil)</a> ·
  <a href="README.es.md">Español</a> ·
  <a href="README.ja.md">日本語</a> ·
  <a href="README.ru.md">Русский</a>
</p>

<p align="center">
  <img src="../branchi-demo.gif" width="820" alt="جولة في عميل Git‏ Branchi" />
</p>

**Branchi** عميل Git مكتبي مجاني ومفتوح المصدر (MIT) لأنظمة ويندوز وmacOS ولينكس، بنواة مكتوبة بلغة **Rust** وواجهة **Flutter**. يغطي العمل اليومي مع Git، ويضيف ما تفتقده معظم البرامج المشابهة: **تحديث جميع المستودعات في مجلد دفعة واحدة**، و**تقارير نشاط للمستودع ولكل مؤلف**، و**طرفية مدمجة**، ودعم كامل **للغة العربية والكتابة من اليمين إلى اليسار**.

إذا كنت تبحث عن برنامج Git بواجهة عربية أو عن بديل لبرامج Fork أو Sourcetree أو GitHub Desktop أو GitKraken أو TortoiseGit، فجرّب Branchi.

واجهة Branchi متاحة بالعربية والإنجليزية والفارسية والصينية المبسطة والبرتغالية البرازيلية والإسبانية واليابانية والروسية.

## المزايا

- سجل الإيداعات (commits) مع الفروع والبحث وعرض الفروقات ملفًا بملف
- تجميع الفروع في مجلدات (`feature/` و`hotfix/` وغيرها)، مع الدمج وإعادة التأسيس (rebase) والإنشاء والحذف بالنقر بالزر الأيمن
- اختيار الملفات المراد إيداعها بدقة، أو الإيداع والدفع في خطوة واحدة
- التغييرات المخبّأة (stash) وأشجار العمل (worktrees) للعمل على عدة فروع في الوقت نفسه
- الجلب والسحب والدفع؛ السحب بطريقة fast-forward فقط ولا يستبدل التغييرات غير المودعة
- سحب تلقائي مجدول للفرع الحالي
- تحديث آمن لجميع المستودعات في مجلد دفعة واحدة
- تقارير نشاط للمستودع بأكمله ولكل مؤلف، لأي فترة زمنية
- فتح عدة مستودعات في ألسنة تبويب منفصلة
- محرر شيفرة وطرفية مدمجان
- دعم وسيط HTTP وHTTPS وSOCKS5 لجميع المستودعات أو لكل مستودع
- تخطيط كامل من اليمين إلى اليسار، وتقويم ميلادي وهجري شمسي (جلالي)، ومظهر فاتح وداكن
- لا حاجة إلى تثبيت Git منفصلًا للعمل اليومي

## لقطات الشاشة

<p>
  <img src="../screenshots/history.png" width="400" alt="سجل الإيداعات" />
  <img src="../screenshots/changes.png" width="400" alt="التغييرات والإيداع" />
</p>
<p>
  <img src="../screenshots/folder-update.png" width="400" alt="تحديث جميع المستودعات في مجلد" />
  <img src="../screenshots/report.png" width="400" alt="تقرير نشاط المستودع" />
</p>
<p>
  <img src="../screenshots/worktrees.png" width="400" alt="أشجار العمل وتبديل الفروع" />
  <img src="../screenshots/stashes.png" width="400" alt="التغييرات المخبّأة" />
</p>

## التثبيت

### Windows (Scoop)

<div dir="ltr">

```powershell
scoop bucket add branchi https://github.com/mbpcoder/Branchi
scoop install branchi
```

</div>

أو نزّل `branchi-setup.exe` من [أحدث إصدار](https://github.com/mbpcoder/Branchi/releases/latest).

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

لم يُوقَّع Branchi بعد بمعرّف Apple Developer ID، لذا اسمح بالتشغيل الأول بهذا الأمر:

<div dir="ltr">

```bash
xattr -dr com.apple.quarantine /Applications/Branchi.app
```

</div>

أو نزّل `branchi-macos.dmg` من [أحدث إصدار](https://github.com/mbpcoder/Branchi/releases/latest).

## مزيد من المعلومات

تجد دليل المزايا الكامل والبناء من المصدر وتوقيع الشيفرة والخصوصية في [README بالإنجليزية](../../README.md).

## الترخيص

يُنشر Branchi بموجب [رخصة MIT](../../LICENSE).

</div>
