# Branchi — cliente Git gratuito y de código abierto para Windows, macOS y Linux

<p align="center">
  <a href="../../README.md">English</a> ·
  <a href="README.fa.md">فارسی</a> ·
  <a href="README.ar.md">العربية</a> ·
  <a href="README.zh-CN.md">简体中文</a> ·
  <a href="README.pt-BR.md">Português (Brasil)</a> ·
  <b>Español</b> ·
  <a href="README.ja.md">日本語</a> ·
  <a href="README.ru.md">Русский</a>
</p>

<p align="center">
  <img src="../branchi-demo.gif" width="820" alt="Demostración del cliente Git Branchi" />
</p>

**Branchi** es un cliente Git de escritorio, gratuito y de código abierto (MIT), para Windows, macOS y Linux, con núcleo en **Rust** e interfaz en **Flutter**. Cubre el trabajo diario y añade lo que falta en la mayoría de las interfaces gráficas para Git: **actualizar todos los repositorios de una carpeta a la vez**, **informes de actividad del repositorio y de cada autor** y una **terminal integrada**.

Si buscas una interfaz gráfica para Git o una alternativa a Fork, Sourcetree, GitHub Desktop, GitKraken o TortoiseGit, prueba Branchi.

La interfaz de la aplicación está disponible en español, inglés, persa, árabe, chino simplificado, portugués de Brasil, japonés y ruso.

## Funciones

- Historial con ramas, búsqueda de commits y diferencias archivo por archivo
- Ramas agrupadas en carpetas (`feature/`, `hotfix/`, …), con merge, rebase, creación y eliminación desde el clic derecho
- Elige exactamente los archivos del commit, o haz commit y push en un solo paso
- Stashes y worktrees para trabajar en varias ramas a la vez
- Fetch, pull y push; el pull es solo fast-forward y nunca sobrescribe cambios sin confirmar
- Pull automático y programado de la rama actual
- Actualización segura de todos los repositorios de una carpeta a la vez
- Informes de actividad de todo el repositorio y de cada autor, en cualquier periodo
- Varios repositorios abiertos en pestañas
- Editor de código y terminal integrados
- Proxy HTTP, HTTPS o SOCKS5, para todos los repositorios o para cada uno
- Temas claro y oscuro
- No hace falta instalar Git por separado para el uso diario

## Capturas de pantalla

<p>
  <img src="../screenshots/history.png" width="400" alt="Historial de commits" />
  <img src="../screenshots/changes.png" width="400" alt="Cambios y commit" />
</p>
<p>
  <img src="../screenshots/folder-update.png" width="400" alt="Actualización de todos los repositorios Git de una carpeta" />
  <img src="../screenshots/report.png" width="400" alt="Informe de actividad del repositorio" />
</p>
<p>
  <img src="../screenshots/worktrees.png" width="400" alt="Worktrees y cambio de rama" />
  <img src="../screenshots/stashes.png" width="400" alt="Stashes" />
</p>

## Instalación

### Windows (Scoop)

```powershell
scoop bucket add branchi https://github.com/mbpcoder/Branchi
scoop install branchi
```

O descarga `branchi-setup.exe` desde la [última versión](https://github.com/mbpcoder/Branchi/releases/latest).

### Linux (Snap)

```bash
sudo snap install branchi --classic
```

### macOS (Homebrew)

```bash
brew tap mbpcoder/branchi https://github.com/mbpcoder/Branchi
brew install --cask branchi
```

Branchi aún no está firmado con un Apple Developer ID. Para permitir el primer inicio, ejecuta:

```bash
xattr -dr com.apple.quarantine /Applications/Branchi.app
```

O descarga `branchi-macos.dmg` desde la [última versión](https://github.com/mbpcoder/Branchi/releases/latest).

## Más información

La guía completa de funciones, la compilación desde el código fuente, la firma de código y la política de privacidad están en el [README en inglés](../../README.md).

## Licencia

Branchi se distribuye bajo la [licencia MIT](../../LICENSE).
